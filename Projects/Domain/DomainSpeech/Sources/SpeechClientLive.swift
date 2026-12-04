//
//  SpeechClientLive.swift
//  DomainSpeechImplementation
//
//  Created by 서정원 on 26/07/29.
//

import AVFoundation
import ComposableArchitecture
import DomainSpeechInterface
import os

extension SpeechClient: @retroactive DependencyKey {
    /// 단일 매니저(캡처·재생)를 공유하는 liveValue — 세션 화면 재진입에도 같은 매니저를 쓴다.
    public static let liveValue: SpeechClient = {
        let capture = AudioCaptureManager()
        let playback = AudioPlaybackManager()
        return SpeechClient(
            startCapture: { await capture.startCapture() },
            stopCapture: { await capture.stopCapture() },
            play: { await playback.play($0) },
            playStream: { await playback.playStream(url: $0, headers: $1) },
            startSessionAudioRecording: { await capture.startSessionAudioRecording() },
            finishSessionAudioRecording: { await capture.finishSessionAudioRecording() },
            setSessionAudioMuted: { await capture.setSessionAudioMuted($0) },
            startAnswerRecording: { await capture.startAnswerRecording() },
            answerAudio: { await capture.finishAnswerRecording() },
            stopPlayback: { await playback.stop() }
        )
    }()
}

/// 단일 AVAudioEngine 소유자 — start/stop 멱등. 실장치 의존이라 유닛 테스트 제외 — 실기기 로그 검증.
/// 피크 레벨·발화 판정은 tap 콜백(직렬)에서 SpeechActivityDetector 가 수행하고, 이벤트만 스트림으로 흘린다.
/// 같은 tap 이 파일 기록 2계열도 담당한다 — 세션 전구간(합성 입력)·답변 구간(STT 제출).
actor AudioCaptureManager {
    private var engine: AVAudioEngine?
    private var continuation: AsyncStream<SpeechCaptureEvent>.Continuation?
    /// tap 설치 시점의 입력 포맷 — 기록 파일도 반드시 «이 포맷»으로 열어야 한다.
    /// 시작 시점에 inputNode 를 다시 읽으면 라우트 변경(AirPods 연결 등)으로 버퍼 포맷과 갈라져
    /// `AVAudioFile.write` 가 try? 로 못 잡는 NSException 을 던진다.
    private var tapFormat: AVAudioFormat?
    private let sessionRecorder = TapFileRecorder()
    private let answerRecorder = TapFileRecorder()
    /// 현재 엔진의 발화 감지기 — tap 클로저와 같은 인스턴스. 판정 게이트는 답변 구간이 연다.
    private var detector: SpeechActivityDetector?
    /// 시스템 인터럽트 관측기 — 엔진과 수명이 같다(`stopEngine` 이 가장 먼저 뗀다).
    private var interruptionObserver: AudioInterruptionObserver?
    /// 진단 탐침(HILIT_STT_PROBE) — 켜졌을 때만 붙는다. 제품 동작에 관여하지 않는다.
    private var transcriptionProbe: MicTranscriptionProbe?

    func startCapture() -> AsyncStream<SpeechCaptureEvent> {
        stopEngine()   // 재호출 = 기존 캡처 정지 후 재시작 (단일 구독자 계약)

        let (stream, continuation) = AsyncStream<SpeechCaptureEvent>.makeStream()
        do {
            let session = AVAudioSession.sharedInstance()
            // .playAndRecord: 질문 TTS 재생과 마이크 캡처가 한 세션을 공유한다.
            // .defaultToSpeaker: 액세서리가 없을 때 리시버 대신 하단 스피커로 — 없으면 거치 상태에서 거의 안 들린다.
            // .allowBluetoothA2DP: 이어폰 출력 허용 — playAndRecord 는 명시해야 켜진다(playback 계열만 자동).
            //   입력은 A2DP 가 출력 전용이라 내장 마이크로 남는다. HFP(.allowBluetoothHFP)는 **같이 켜지 않는다** —
            //   양쪽을 지원하는 기기(AirPods)에서 CoreAudio 가 HFP 를 우선해 면접관 음성이 통화 음질로 떨어지고,
            //   답변 녹음까지 8/16kHz 모노가 되어 서버 STT 정확도와 최종 영상 음질이 같이 내려간다.
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            // 알림 인터럽트 면제 — 배너형(다이나믹 아일랜드) 수신 전화는 사용자가 수락하기 전까지 세션을 끊지 않고,
            // 그동안 벨소리는 무음이 된다(벨소리가 면접 녹음·STT 에 섞이지도 않는다). 전체 화면형 수신·수락은 면제가 안 돼
            // 여전히 끊기므로 `interrupted` 가 받는다. 실패해도 캡처는 막지 않는다 — 그저 배너 수신도 인터럽트가 될 뿐이다.
            try? session.setPrefersNoInterruptionsFromSystemAlerts(true)
            // 면제가 실제로 걸렸는지 읽어 남긴다 — 실기기에서 «수신 배너에도 세션이 끊긴다» 면 먼저 이 값을 본다.
            let observation = AudioInterruptionObserver.supportsLifecycleNotifications ? "생명주기(iOS 27+)" : "interruptionNotification"
            Logger.audioSession.notice(
                "알림 인터럽트 면제 \(session.prefersNoInterruptionsFromSystemAlerts) — 인터럽트 관측: \(observation, privacy: .public)"
            )
            try session.setActive(true)

            let engine = AVAudioEngine()
            let input = engine.inputNode
            let format = input.outputFormat(forBus: 0)
            guard format.sampleRate > 0, format.channelCount > 0 else {
                throw CaptureSetupError.invalidInputFormat
            }

            let detector = SpeechActivityDetector()
            let sessionRecorder = sessionRecorder
            let answerRecorder = answerRecorder
            // 진단 탐침 — HILIT_STT_PROBE 없으면 nil 이라 제품 경로엔 없는 것과 같다.
            let probe = MicTranscriptionProbe.makeIfEnabled()
            probe?.start()
            input.installTap(onBus: 0, bufferSize: 4096, format: format) { buffer, when in
                sessionRecorder.write(buffer, at: when)
                answerRecorder.write(buffer, at: when)
                probe?.append(buffer)
                for event in detector.process(buffer) {
                    continuation.yield(event)
                }
            }
            engine.prepare()
            try engine.start()

            self.engine = engine
            self.tapFormat = format
            self.detector = detector
            self.continuation = continuation
            self.transcriptionProbe = probe
            // 시스템이 세션을 끊으면(수신 전화 수락·알람 등) 마이크 tap 이 말없이 멈춘다 — 스트림으로 알려 소비처가 동결하게 한다.
            self.interruptionObserver = AudioInterruptionObserver { continuation.yield(.interrupted) }
            // 소비자가 for-await 를 취소(effect 취소)해도 엔진이 남지 않게 정지를 건다.
            continuation.onTermination = { _ in
                Task { await self.stopCapture() }
            }
        } catch {
            continuation.yield(.captureFailed(String(describing: error)))
            continuation.finish()
        }
        return stream
    }

    func stopCapture() {
        stopEngine()   // 진행 중이던 기록 폐기(파일 삭제)도 여기서 함께 일어난다
        continuation?.finish()
        continuation = nil
    }

    func startSessionAudioRecording() {
        guard let tapFormat else { return }   // 캡처 미가동 — 조용히 무시(합성 스킵 → 영상 없는 리포트)
        // 파일명은 매번 유일하게 — 산출물이 recorder 손을 떠나 합성(8~10초, 홈 복귀 뒤 화면 수명 밖)에서
        // 읽히는 동안 다음 면접의 begin 이 같은 경로를 지우면 안 된다. 삭제는 합성부·discard 몫(고정명과 동일).
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("interview-session-audio-\(UUID().uuidString).m4a")
        sessionRecorder.begin(url: url, format: tapFormat)
    }

    func finishSessionAudioRecording() -> SessionAudioRecording? {
        guard let (url, startedAt) = sessionRecorder.finishKeepingFile() else { return nil }
        return SessionAudioRecording(fileURL: url, startedAtHostSeconds: startedAt)
    }

    /// AI 발화 구간 무음화 토글 — 세션 기록기에만 건다(답변 기록기는 answering 에만 돌아 무관).
    /// 기록 미시작·캡처 미가동이면 플래그만 남고 아무 일도 없다(write 가 없으니 무해).
    func setSessionAudioMuted(_ muted: Bool) {
        sessionRecorder.setMuted(muted)
    }

    func startAnswerRecording() {
        guard let tapFormat else { return }   // 캡처 미가동 — 조용히 무시(서버 판정 위임)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("interview-answer.m4a")
        answerRecorder.begin(url: url, format: tapFormat)
        // 발화 판정도 «답변 구간» 과 함께 연다 — AI 발화 중 스피커 에코가 사용자 발화로 잡히지 않고,
        // 질문마다 판정 상태가 처음부터 시작한다(이 호출이 곧 answering 진입 신호다).
        detector?.startListening()
    }

    func finishAnswerRecording() -> Data? {
        detector?.stopListening()
        return answerRecorder.finishTakingData()
    }

    private func stopEngine() {
        // 관측은 가장 먼저 뗀다 — 아래 `setActive(false)` 가 «우리가 끈» 신호를 인터럽트로 올리지 않게.
        interruptionObserver?.stop()
        interruptionObserver = nil
        // 캡처가 사라지는 유일한 길목(정지·재진입 공통) — 진행 중 기록은 쓸모가 없으니 파일까지 폐기한다.
        // 살려두면 재시작 후 옛 파일에 이어 붙고 첫 버퍼 시각도 옛것이라 립싱크가 정지 공백만큼 어긋난다.
        sessionRecorder.discard()
        answerRecorder.discard()
        transcriptionProbe?.stop()
        transcriptionProbe = nil
        guard let engine else { return }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        self.engine = nil
        self.tapFormat = nil
        self.detector = nil
        // 알림 인터럽트 면제는 면접 캡처 동안만 — 세션을 끄기 전에 되돌린다(앱이 쓰는 다른 오디오에 남기지 않는다).
        try? AVAudioSession.sharedInstance().setPrefersNoInterruptionsFromSystemAlerts(false)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private enum CaptureSetupError: Error {
        case invalidInputFormat
    }
}

/// 버퍼 → 레벨·발화 이벤트 변환기. 판정 기준은 dBFS 가 아니라 **진폭 비율**(풀스케일 1.0 대비 피크)이다.
/// tap 콜백(오디오 스레드)과 `startListening`/`stopListening`(액터)이 만나므로 락으로 좁게 보호한다 (@unchecked 근거).
/// 임계·주기 상수는 실기기 튜닝 여지 — [[interview#음성 캡처]].
final class SpeechActivityDetector: @unchecked Sendable {
    /// 레벨 로그 주기.
    static let levelInterval: TimeInterval = 1.0
    /// 발화 시작 임계 — 피크가 풀스케일의 8%(≈ −21.9 dBFS) 이상인 버퍼를 «시끄러운 구간» 으로 센다.
    static let speechStartAmplitude: Float = 0.08
    /// 발화 시작 확정에 필요한 «연속» 시끄러운 버퍼 수 — 중간에 한 버퍼라도 임계 미만이면 처음부터 센다.
    static let speechStartConsecutiveBuffers = 2
    /// 침묵 임계 — 피크가 풀스케일의 3%(≈ −30.5 dBFS) 미만이면 침묵이고, speechEndHold 지속되면 speechEnded (히스테리시스).
    static let silenceAmplitude: Float = 0.03
    static let speechEndHold: TimeInterval = 1.0
    /// 무음 바닥값 — log10(0) 방지 겸 dBFS 하한 (level 로그 전용).
    static let silenceFloor: Float = -160

    private let lock = NSLock()
    /// 발화 판정 게이트 — 닫혀 있으면 speechStarted·speechEnded 를 내지 않는다(level 로그는 항상 흐른다).
    /// 답변 구간(`startAnswerRecording` ~ `answerAudio`)에만 연다 — 질문 TTS 가 스피커로 나오는 동안
    /// 마이크에 섞인 에코가 «사용자 발화» 로 잡히지 않게 하려는 것이다.
    private var isListening = false
    private var isSpeaking = false
    private var loudStreak = 0
    private var silenceElapsed: TimeInterval = 0
    private var windowElapsed: TimeInterval = 0
    private var windowPeak: Float = 0

    /// 발화 판정 시작 — 이전 판정 상태(발화 중·연속 카운트)를 비우고 처음부터 센다.
    func startListening() {
        lock.lock()
        defer { lock.unlock() }
        isListening = true
        resetSpeechState()
    }

    /// 발화 판정 정지 — 멱등.
    func stopListening() {
        lock.lock()
        defer { lock.unlock() }
        isListening = false
        resetSpeechState()
    }

    /// tap 버퍼 한 개 = 한 구간. 전 채널의 최대 절댓값이 그 구간의 피크다.
    func process(_ buffer: AVAudioPCMBuffer) -> [SpeechCaptureEvent] {
        guard let channelData = buffer.floatChannelData, buffer.frameLength > 0,
              buffer.format.sampleRate > 0
        else { return [] }

        let frameCount = Int(buffer.frameLength)
        var peak: Float = 0
        for channel in 0..<Int(buffer.format.channelCount) {
            let samples = channelData[channel]
            for index in 0..<frameCount {
                peak = max(peak, abs(samples[index]))
            }
        }
        return process(peak: peak, duration: Double(frameCount) / buffer.format.sampleRate)
    }

    /// 구간 하나의 피크(0…1)와 길이로 판정한다 — 버퍼 없이도 호출할 수 있어 유닛 테스트가 쓴다.
    func process(peak: Float, duration: TimeInterval) -> [SpeechCaptureEvent] {
        lock.lock()
        defer { lock.unlock() }
        var events: [SpeechCaptureEvent] = []

        if isListening {
            if !isSpeaking {
                // 시작 — 시끄러운 구간이 «연속» 으로 이어져야 한다. 끊기면 카운트를 비운다.
                loudStreak = peak >= Self.speechStartAmplitude ? loudStreak + 1 : 0
                if loudStreak >= Self.speechStartConsecutiveBuffers {
                    isSpeaking = true
                    loudStreak = 0
                    silenceElapsed = 0
                    events.append(.speechStarted)
                }
            } else if peak < Self.silenceAmplitude {
                // 종료 — 침묵 임계 미만이 speechEndHold 지속돼야 한다. 한 구간이라도 넘으면 처음부터 잰다.
                silenceElapsed += duration
                if silenceElapsed >= Self.speechEndHold {
                    isSpeaking = false
                    silenceElapsed = 0
                    events.append(.speechEnded)
                }
            } else {
                silenceElapsed = 0
            }
        }

        // 레벨 로그 — 1초 윈도의 피크를 dBFS 로 방출 (짧은 발화도 로그에 드러나게, 임계와 같은 피크 기준).
        windowPeak = max(windowPeak, peak)
        windowElapsed += duration
        if windowElapsed >= Self.levelInterval {
            events.append(.level(Self.decibels(fromAmplitude: windowPeak)))
            windowElapsed = 0
            windowPeak = 0
        }

        return events
    }

    /// 진폭(0…1) → dBFS. 0 은 `silenceFloor` 로 받는다.
    static func decibels(fromAmplitude amplitude: Float) -> Float {
        max(20 * log10(max(amplitude, .leastNonzeroMagnitude)), silenceFloor)
    }

    private func resetSpeechState() {
        isSpeaking = false
        loudStreak = 0
        silenceElapsed = 0
    }
}
