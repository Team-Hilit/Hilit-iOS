//
//  AudioInterruptionObserverTests.swift
//  DomainSpeechTests
//
//  Created by 서정원 on 26/12/04.
//

import AVFoundation
import os
import Testing

@testable import DomainSpeechImplementation

// 시스템 인터럽트는 실기기에서만 나지만 «알림 → 콜백» 배선은 합성 알림으로 닫을 수 있다.
// 격리된 NotificationCenter 와 옛 경로 강제(`usesLifecycleNotifications: false`)로 실행 OS(iOS 27 포함)와 무관하게
// 같은 경로를 본다. iOS 27 생명주기 경로(`DeactivationContext`)는 시스템만 만들 수 있어 실기기 몫이다.
struct AudioInterruptionObserverTests {
    private let session = AVAudioSession.sharedInstance()

    /// 알림이 오면 `count` 를 올리는 옛 경로 관측기.
    private func makeObserver(center: NotificationCenter, count: OSAllocatedUnfairLock<Int>) -> AudioInterruptionObserver {
        AudioInterruptionObserver(session: session, center: center, usesLifecycleNotifications: false) {
            count.withLock { $0 += 1 }
        }
    }

    private func post(_ type: AVAudioSession.InterruptionType, on center: NotificationCenter, from object: Any? = nil) {
        center.post(
            name: AVAudioSession.interruptionNotification,
            object: object ?? session,
            userInfo: [AVAudioSessionInterruptionTypeKey: type.rawValue]
        )
    }

    @Test("옛 알림의 began 은 한 번 알린다")
    func beganNotifiesOnce() {
        let center = NotificationCenter()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let observer = makeObserver(center: center, count: count)

        withExtendedLifetime(observer) {
            post(.began, on: center)
            #expect(count.withLock { $0 } == 1)
        }
    }

    // 끝은 보지 않는다 — 소비처가 되살리지 않고 동결해 끝낸다(옛 알림은 끝 신호가 안 올 수도 있다).
    @Test("옛 알림의 ended 는 알리지 않는다")
    func endedIsIgnored() {
        let center = NotificationCenter()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let observer = makeObserver(center: center, count: count)

        withExtendedLifetime(observer) {
            post(.began, on: center)
            post(.ended, on: center)
            #expect(count.withLock { $0 } == 1)   // began 한 번뿐 — ended 가 더하지 않았다
        }
    }

    @Test("다른 객체가 보낸 알림은 무시한다 — 우리 세션의 인터럽트만 본다")
    func foreignSenderIsIgnored() {
        let center = NotificationCenter()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let observer = makeObserver(center: center, count: count)

        withExtendedLifetime(observer) {
            post(.began, on: center, from: NSObject())
            #expect(count.withLock { $0 } == 0)
        }
    }

    // 정리 쪽 `setActive(false)` 나 재시작이 «우리가 끈» 신호를 인터럽트로 올리지 않게 stop 이 먼저 뗀다.
    @Test("stop 뒤에는 알리지 않고, stop 은 멱등이다")
    func stopDetachesObserver() {
        let center = NotificationCenter()
        let count = OSAllocatedUnfairLock(initialState: 0)
        let observer = makeObserver(center: center, count: count)

        observer.stop()
        observer.stop()
        post(.began, on: center)
        #expect(count.withLock { $0 } == 0)
    }

    @Test("관측기가 해제되면 관측도 끝난다 — 알림 센터에 죽은 클로저가 남지 않는다")
    func deallocationDetachesObserver() {
        let center = NotificationCenter()
        let count = OSAllocatedUnfairLock(initialState: 0)
        var observer: AudioInterruptionObserver? = makeObserver(center: center, count: count)

        observer = nil
        post(.began, on: center)
        #expect(count.withLock { $0 } == 0)
        _ = observer
    }

    @Test("옛 알림 userInfo 판정 — began 만 참이고 모르는 모양은 거짓이다")
    func interruptionBeganParsing() {
        let began: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.began.rawValue]
        let ended: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: AVAudioSession.InterruptionType.ended.rawValue]
        let garbage: [AnyHashable: Any] = [AVAudioSessionInterruptionTypeKey: "began"]

        #expect(AudioInterruptionObserver.isInterruptionBegan(began))
        #expect(!AudioInterruptionObserver.isInterruptionBegan(ended))
        #expect(!AudioInterruptionObserver.isInterruptionBegan(garbage))   // 잘못 동결하는 쪽이 놓치는 쪽보다 비싸다
        #expect(!AudioInterruptionObserver.isInterruptionBegan([:]))
        #expect(!AudioInterruptionObserver.isInterruptionBegan(nil))
    }
}
