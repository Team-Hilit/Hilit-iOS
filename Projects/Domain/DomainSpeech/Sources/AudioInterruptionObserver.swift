//
//  AudioInterruptionObserver.swift
//  DomainSpeechImplementation
//
//  Created by 서정원 on 26/12/04.
//

import AVFoundation
import os

extension Logger {
    /// 오디오 세션 구성·인터럽트 진단 — Console 에서 subsystem `com.hilit.speech` 로 거른다.
    static let audioSession = Logger(subsystem: "com.hilit.speech", category: "audio-session")
}

// @lat: [[interview#음성 캡처]]
/// 오디오 세션 인터럽트 관측기 — 시스템이 앱의 세션을 끊은 «시작» 신호 하나만 알린다.
/// 수신 전화 수락·알람·Siri 처럼 시스템 알림은 활성 세션을 인터럽트한다(Apple «Handling audio interruptions»).
/// 그러면 재생기는 멈추되 완료 콜백(`audioPlayerDidFinishPlaying` 등)은 오지 않고 마이크 tap 도 끊긴다 —
/// 앱이 이 신호를 모르면 질문 TTS 를 영영 기다리고 답변 차례에 마이크가 죽은 채 남는다.
///
/// 끝(`.ended`)은 보지 않는다 — 소비처가 되살리지 않고 동결해 끝내고, 옛 알림은 끝 신호가 안 오면 중단 상태에
/// 갇힐 수 있다고 문서가 경고한다.
///
/// 관측 대상은 실행 OS 로 갈린다(배포 타깃 iOS 17): iOS 27+ 는 `interruptionNotification` 이 deprecated 라
/// 생명주기 알림 `didBecomeInactiveNotification` 의 `source == .system` 을, 그 미만은 `interruptionNotification`
/// 의 `.began` 을 본다. 알림이 도착한 스레드에서 `onInterrupted` 를 부른다 — 이벤트를 흘리는 정도의 가벼운 일만 한다.
///
/// 시스템이 만든 신호라 유닛으로는 옛 경로의 배선(합성 알림)만 닫고 iOS 27 경로는 실기기 몫이다
/// (`DeactivationContext` 는 시스템만 만든다) → `AudioInterruptionObserverTests`.
final class AudioInterruptionObserver {
    /// 실행 OS 가 생명주기 알림(iOS 27+)을 지원하는가.
    static var supportsLifecycleNotifications: Bool {
        if #available(iOS 27.0, *) { true } else { false }
    }

    private let center: NotificationCenter
    private var tokens: [any NSObjectProtocol] = []

    /// - Parameter usesLifecycleNotifications: iOS 27+ 생명주기 알림을 쓸지. 기본은 실행 OS 에 맞춘다 —
    ///   테스트가 옛 경로를 강제하려고 `false` 로 바꾸는 용도다(iOS 27 에서도 합성 알림으로 배선을 볼 수 있게).
    init(
        session: AVAudioSession = .sharedInstance(),
        center: NotificationCenter = .default,
        usesLifecycleNotifications: Bool = AudioInterruptionObserver.supportsLifecycleNotifications,
        onInterrupted: @escaping @Sendable () -> Void
    ) {
        self.center = center
        if usesLifecycleNotifications, #available(iOS 27.0, *) {
            tokens = [
                center.addObserver(forName: AVAudioSession.didBecomeInactiveNotification, object: session, queue: nil) { notification in
                    guard Self.isSystemDeactivation(notification) else { return }
                    Logger.audioSession.notice("오디오 세션 인터럽트 감지 — didBecomeInactive(시스템)")
                    onInterrupted()
                }
            ]
        } else {
            tokens = [
                center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { notification in
                    guard Self.isInterruptionBegan(notification.userInfo) else { return }
                    Logger.audioSession.notice("오디오 세션 인터럽트 감지 — interruptionNotification(began)")
                    onInterrupted()
                }
            ]
        }
    }

    deinit {
        stop()
    }

    /// 관측 해제 — 멱등. 정리 쪽 `setActive(false)` 가 «우리가 끈» 신호를 인터럽트로 올리지 않게 가장 먼저 부른다.
    func stop() {
        for token in tokens {
            center.removeObserver(token)
        }
        tokens = []
    }

    /// 옛 알림의 «시작» 판정 — `AVAudioSessionInterruptionTypeKey` 가 `.began` 일 때만 참이다.
    /// 키가 없거나 해석이 안 되면 거짓 — 잘못 동결하는 쪽이 놓치는 쪽보다 비싸 모르는 알림은 흘려보낸다.
    static func isInterruptionBegan(_ userInfo: [AnyHashable: Any]?) -> Bool {
        guard let rawType = userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
            return false
        }
        return type == .began
    }

    /// 생명주기 알림의 «시스템이 끊음» 판정 — 앱이 직접 끈 것(`.app`, 우리 `setActive(false)`)은 거른다.
    @available(iOS 27.0, *)
    private static func isSystemDeactivation(_ notification: Notification) -> Bool {
        guard let context = notification.userInfo?[AVAudioSession.deactivationContextKey]
                as? AVAudioSession.DeactivationContext else {
            return false
        }
        return context.source == .system
    }
}
