//
//  TapFileRecorder.swift
//  DomainSpeechImplementation
//
//  Created by 서정원 on 26/12/04.
//

import AVFoundation

/// tap 버퍼 → m4a(AAC) 파일 기록기 — iOS 는 mp3 인코딩 미지원이라 AAC(스펙 결정, 스웨거 m4a 명시).
/// 세션 전구간(finishKeepingFile — 합성 입력)과 답변 구간(finishTakingData — STT 제출) 겸용.
/// tap 콜백(오디오 스레드)과 시작/종료(액터)가 만나는 지점이라 락으로 좁게 보호한다 (@unchecked 근거).
final class TapFileRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var file: AVAudioFile?
    private var url: URL?
    /// 첫 버퍼의 호스트시각(초) — 립싱크 오프셋 보정 기준(스펙 §①).
    private var firstBufferHostSeconds: Double?
    /// AI 발화(질문 TTS·마무리 멘트) 구간 — 입력 대신 같은 길이의 무음을 기록한다. 토글 소유는 세션 리듀서.
    private var isMuted = false
    /// 무음 버퍼 재사용 캐시 — tap 주기마다 할당하지 않으려고 들고 있는다(포맷·용량이 어긋나면 재할당).
    private var silenceBuffer: AVAudioPCMBuffer?

    /// 새 기록 시작 — 이전 기록이 남아 있으면 버린다.
    func begin(url: URL, format: AVAudioFormat) {
        lock.lock()
        defer { lock.unlock() }
        try? FileManager.default.removeItem(at: url)
        // AVAudioFile 이 PCM 버퍼를 AAC 로 인코딩해 쓴다.
        file = try? AVAudioFile(forWriting: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount
        ], commonFormat: format.commonFormat, interleaved: format.isInterleaved)
        self.url = file == nil ? nil : url
        firstBufferHostSeconds = nil
    }

    /// 무음 구간 토글 — 진행 중 기록에 즉시 반영된다. 기록 미시작이어도 플래그만 남고 무해하다.
    func setMuted(_ muted: Bool) {
        lock.lock()
        defer { lock.unlock() }
        isMuted = muted
    }

    func write(_ buffer: AVAudioPCMBuffer, at when: AVAudioTime) {
        lock.lock()
        defer { lock.unlock() }
        guard let file else { return }
        // 포맷이 어긋나면 write 는 Swift error 가 아니라 NSException 을 던져 try? 로도 못 막는다 —
        // 이 경우 기록을 포기(스탬프도 안 찍음 → 산출물 nil, 서버 판정·합성 스킵 폴백)한다.
        guard buffer.format == file.processingFormat else { return }
        // 스탬프는 소리 유무가 아니라 «타임라인이 언제 열렸나» 라서 무음 구간에서도 찍는다.
        if firstBufferHostSeconds == nil {
            firstBufferHostSeconds = AVAudioTime.seconds(forHostTime: when.hostTime)
        }
        guard isMuted else {
            try? file.write(from: buffer)
            return
        }
        // 무음도 «같은 길이»를 기록한다 — 건너뛰면 m4a 가 벽시계보다 짧아져 이후 오디오가 통째로
        // 앞으로 밀리고 립싱크·startSec 정렬이 무너진다. 원본 버퍼는 뒤이어 감지기·탐침이 읽으므로 손대지 않는다.
        if let silence = silence(frameLength: buffer.frameLength, format: file.processingFormat) {
            try? file.write(from: silence)
        }
    }

    /// 길이를 맞춘 무음 버퍼 — 캐시를 재사용하되 매번 명시적으로 0 을 채운다
    /// (AVAudioPCMBuffer 메모리는 0 이 보장되지 않고, 재사용분엔 직전 프레임이 남아 있다).
    /// 할당 실패(사실상 없음)면 nil — 그 한 버퍼만 건너뛴다(에코를 남기는 쪽보다 낫다).
    private func silence(frameLength: AVAudioFrameCount, format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let buffer: AVAudioPCMBuffer
        if let cached = silenceBuffer, cached.format == format, cached.frameCapacity >= frameLength {
            buffer = cached
        } else {
            guard let allocated = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameLength) else { return nil }
            silenceBuffer = allocated
            buffer = allocated
        }
        buffer.frameLength = frameLength
        // `mutableAudioBufferList` 의 mDataByteSize 는 frameLength 가 아니라 **frameCapacity** 기준이라
        // (AVAudioBuffer.h) 매번 전량을 0 으로 덮는다 — frameLength 만큼만 지우는 «최적화» 는 캐시에
        // 남은 직전 프레임을 되살릴 수 있다.
        for audioBuffer in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            memset(audioBuffer.mData, 0, Int(audioBuffer.mDataByteSize))
        }
        return buffer
    }

    /// 기록을 닫고 (파일 URL, 첫 버퍼 시각) 반환 — 파일은 유지(합성부가 삭제). 기록 없음·실패는 nil.
    func finishKeepingFile() -> (URL, Double)? {
        lock.lock()
        defer { lock.unlock() }
        file = nil   // AVAudioFile 은 해제 시점에 닫힌다
        defer { url = nil; firstBufferHostSeconds = nil }
        guard let url else { return nil }
        guard let firstBufferHostSeconds else {
            // 버퍼를 한 번도 못 받은 기록 — 넘길 산출물이 없으니 파일도 여기서 지운다. 밖에선 URL 을 모르고,
            // 유일 파일명이라 다음 begin 의 덮어쓰기도 없어 안 지우면 그대로 샌다.
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return (url, firstBufferHostSeconds)
    }

    /// 기록을 닫고 내용을 돌려준 뒤 파일 즉시 삭제 — 기록 없음·실패는 nil.
    func finishTakingData() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        file = nil
        let data = url.flatMap { try? Data(contentsOf: $0) }
        if let url { try? FileManager.default.removeItem(at: url) }
        url = nil
        firstBufferHostSeconds = nil
        return data
    }

    /// 진행 중 기록 폐기 — 파일 삭제(멱등). stopCapture 정리 경로.
    func discard() {
        lock.lock()
        defer { lock.unlock() }
        file = nil
        if let url { try? FileManager.default.removeItem(at: url) }
        url = nil
        firstBufferHostSeconds = nil
        // 매니저는 앱 수명 인스턴스다 — 마무리 멘트 무음(해제 없음)으로 끝난 세션의 true 가 다음 면접까지
        // 남지 않게 여기서 되돌린다. (기록 «시작» 시 리셋은 하지 않는다 — 토글 소유는 세션 리듀서)
        isMuted = false
    }
}
