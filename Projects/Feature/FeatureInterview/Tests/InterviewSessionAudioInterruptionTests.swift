//
//  InterviewSessionAudioInterruptionTests.swift
//  FeatureInterviewTests
//
//  Created by 서정원 on 26/12/04.
//

import ComposableArchitecture
import DomainInterviewInterface
import DomainRecordingInterface
import DomainSpeechInterface
import Foundation
import Testing

@testable import FeatureInterviewImplementation

// @lat: [[interview#세션]]
// 오디오 세션 인터럽트(수신 전화 수락·알람 등) = 백그라운드와 같은 동결(2026-12-04, #173) — 이벤트 연결·순서·가드를 고정한다.
// 동결 본체의 세부(시계 정지·입력 잠금·held 값)는 `InterviewSessionBackgroundTests` 가 이미 고정하니 여기선 «같은 길을 탄다» 만 본다.
@MainActor
struct InterviewSessionAudioInterruptionTests {
    @Test("인터럽트는 마감→suspend(쌍)→stopCapture 순서로 동결하고 held 를 누적초로 갱신한다")
    func interruptionFreezesInOrder() async {
        var state = InterviewSessionFeature.State.fixture(hasStarted: true)
        state.hasRecording = true
        // 화면 경과초(60) ≠ 세그먼트 누적초(45.6→46) — 백그라운드 동결 테스트와 같은 이유로 값을 벌려 둔다.
        state.elapsedSeconds = 60
        state.toast = .exitUnlocked
        let calls = LockIsolated<[String]>([])
        let saved = LockIsolated<HeldSession?>(nil)
        let store = TestStore(initialState: state) { InterviewSessionFeature() }
        store.dependencies.speechClient.finishSessionAudioRecording = {
            calls.withValue { $0.append("finish") }
            return SessionAudioRecording(fileURL: URL(fileURLWithPath: "/tmp/a.m4a"), startedAtHostSeconds: 1)
        }
        store.dependencies.recordingClient.suspendRecording = { audio in
            calls.withValue { $0.append("suspend(\(audio == nil ? "무음" : "쌍"))") }
            return 45.6
        }
        store.dependencies.speechClient.stopCapture = { calls.withValue { $0.append("stopCapture") } }
        store.dependencies.heldSessionStore.save = { saved.setValue($0) }

        await store.send(.inner(.audioInterrupted)) {
            $0.isInterrupted = true
            $0.toast = nil
        }
        // 이탈 통보는 마감·held 갱신이 끝난 뒤에 나간다 — 받은 상위가 cover 를 닫으며 이 effect 를 취소해서다.
        await store.receive(\.delegate.interrupted)
        await store.finish()
        #expect(calls.value == ["finish", "suspend(쌍)", "stopCapture"])
        #expect(saved.value == HeldSession(sessionId: state.sessionId, recordedSeconds: 46))
    }

    // 캡처 스트림이 `.interrupted` 를 흘리면 세션이 그걸 받아 동결해야 한다. 안 받으면 인터럽트로 멈춘 질문 TTS 는
    // 완료도 실패도 알리지 않아 `asking` 에서 영영 기다린다 — 재생 스트림을 «끝나지 않게» 둔 게 그 상황이다.
    @Test("캡처 스트림의 interrupted 이벤트가 동결로 이어진다 — 멈춘 질문 재생을 기다리다 갇히지 않는다", .timeLimit(.minutes(1)))
    func captureInterruptedEventFreezesSession() async {
        let store = TestStore(initialState: .fixture()) {
            InterviewSessionFeature()
        } withDependencies: {
            $0.ignoreHeldSessionSave()
            $0.continuousClock = TestClock()
            $0.recordingClient.startPreview = { nil }
            $0.recordingClient.startRecording = { _, _ in 0 }
            $0.recordingClient.suspendRecording = { _ in nil }
            $0.speechClient.startCapture = {
                AsyncStream {
                    $0.yield(.interrupted)
                    $0.finish()
                }
            }
            $0.speechClient.startSessionAudioRecording = {}
            $0.speechClient.finishSessionAudioRecording = { nil }
            $0.speechClient.stopCapture = {}
            $0.speechClient.setSessionAudioMuted = { _ in }
            $0.speechClient.playStream = { _, _ in AsyncStream { _ in } }   // 완료도 실패도 없는 재생
            $0.interviewClient.questionAudioStream = { stubAudioStream($0, $1) }
        }
        store.exhaustivity = .off

        await store.send(.view(.onAppear))
        await store.receive(\.inner.recordingStarted)
        await store.receive(\.inner.audioInterrupted)
        await store.receive(\.delegate.interrupted)
        #expect(store.state.isInterrupted)
    }

    @Test("랩업(마무리 멘트) 중 인터럽트 — 멈춘 재생을 기다리지 않고 그 자리에서 span 을 닫아 즉시 마감한다")
    func interruptionDuringWrapUpFinishesImmediately() async {
        var state = InterviewSessionFeature.State.fixture(hasStarted: true)
        state.hasRecording = true
        state.isWrappingUp = true
        state.wrapUpStartedAt = 500
        state.elapsedSeconds = 503
        let ref = RecordingRef(sessionId: state.sessionId, fileURL: URL(fileURLWithPath: "/tmp/m.mp4"), durationSeconds: 503)
        let store = TestStore(initialState: state) { InterviewSessionFeature() }
        store.dependencies.speechClient.finishSessionAudioRecording = { nil }
        store.dependencies.speechClient.stopCapture = {}
        store.dependencies.recordingClient.stopRecording = { _ in ref }

        await store.send(.inner(.audioInterrupted)) {
            $0.isWrappingUp = false
            $0.wrapUpSpan = InterviewVideoWrapUpSpan(wrapUpStartSec: 500, wrapUpEndSec: 503)
            $0.isFinishing = true
        }
        await store.receive(\.inner.recordingStopped)
        await store.receive(\.delegate.finished)
    }

    // 백그라운드와 인터럽트는 한꺼번에 올 수 있다(통화 수락 → 전화 앱이 앞으로) — 두 번째는 첫 동결이 `reduceInner` 첫 줄에서 막는다.
    @Test("이미 동결된 세션의 인터럽트는 무시된다 — 백그라운드와 겹쳐도 이중 동결이 없다")
    func interruptionAfterFreezeIsIgnored() async {
        var state = InterviewSessionFeature.State.fixture(hasStarted: true)
        state.isInterrupted = true
        let store = TestStore(initialState: state) { InterviewSessionFeature() }

        await store.send(.inner(.audioInterrupted))   // 상태 무변화·effect 없음(미스텁 의존성이 호출을 잡는다)
    }

    @Test("합성 중(isFinishing) 인터럽트는 동결하지 않는다 — 이미 종료 확정 구간")
    func interruptionDuringFinishingIsIgnored() async {
        var state = InterviewSessionFeature.State.fixture(hasStarted: true)
        state.isFinishing = true
        let store = TestStore(initialState: state) { InterviewSessionFeature() }

        await store.send(.inner(.audioInterrupted))   // 상태 무변화
    }

    @Test("시작 전(hasStarted false) 인터럽트는 무시된다 — 닫을 세그먼트도 갱신할 누적초도 없다")
    func interruptionBeforeStartIsIgnored() async {
        let store = TestStore(initialState: .fixture()) { InterviewSessionFeature() }

        await store.send(.inner(.audioInterrupted))   // 상태 무변화
    }
}
