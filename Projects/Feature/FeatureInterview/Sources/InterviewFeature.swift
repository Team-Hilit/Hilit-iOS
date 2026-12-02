//
//  InterviewFeature.swift
//  FeatureInterview
//
//  Created by 서정원 on 26/07/25.
//

import ComposableArchitecture
import DomainInterviewInterface
import DomainInterviewReportInterface
import DomainRecordingInterface
import DomainSpeechInterface

/// 재개 진입 시드(스펙 ③④) — confirmResume 의 최신 턴 질문 + 표시용 근사 누적초(held 값).
/// raw 축 확정은 세션 진입의 `startRecording` 반환(에셋 실측)이 한다.
public struct InterviewResumeSeed: Equatable, Sendable {
    public let question: NextQuestion
    public let approximateElapsedSeconds: Int

    public init(question: NextQuestion, approximateElapsedSeconds: Int) {
        self.question = question
        self.approximateElapsedSeconds = approximateElapsedSeconds
    }
}

// @lat: [[interview#코디네이터]]
/// Part 2 면접 흐름 코디네이터 — 도메인 내부 화면 전환(준비 → 세션 → 실패)만 담당한다.
/// 화면들은 delegate 로만 신호를 올리고, 이 리듀서가 screen 을 갈아끼운다.
/// 종료엔 화면이 없다 — 산출물을 업로드 큐에 접수(소유권 이전)하고 장치를 정지한 뒤 즉시 홈으로 통보한다(스펙 ①).
/// 흐름 밖(보고서 진입·닫기)은 다시 delegate 로 AppFeature 에 올린다 (D1 — cross-feature 조립은 AppFeature).
/// 세션 payload(sessionId — 온보딩 분석 산출물)는 `State(sessionId:)` 로 받는다 — AppFeature 배선은 작업 D.
@Reducer
public struct InterviewFeature {
    /// 리포트 생성 폴링 주기 — [[api#Interview Report]] 의 3~5초 규약. 리포트 화면(`ReportMainFeature`)과 같은 계약이다.
    static let reportPollInterval: Duration = .seconds(3)
    /// 대기 상한(≈1분). 채점 SLA 는 이보다 길 수 있어 무한정 붙잡지 않는다 — 넘으면 그대로 홈으로 보내고
    /// 홈 목록의 «생성 중» 카드가 이어받는다(리포트 화면이 다시 폴링한다).
    static let reportPollLimit = 20

    /// 면접 흐름 하위 화면 — push 스택이 아니라 전면 교체라 StackState 대신 enum destination.
    @Reducer
    public enum Screen {
        case readiness(InterviewReadinessFeature)
        case session(InterviewSessionFeature)
        case failure(InterviewFailureFeature)
    }

    @ObservableState
    public struct State: Equatable {
        public var screen: Screen.State
        /// 온보딩 분석이 만든 세션 id — 흐름 내내 같은 세션을 쓴다.
        public let sessionId: Int
        /// 재개 진입 시드 — 있으면 «이어서 진행» 이다. 준비 화면의 시작 탭이 이 시드로 세션을 연다.
        /// 이 값이 «재개냐» 의 단일 근거다 — 시작 전환·뒤로가기 분기가 모두 여기를 본다.
        public let resumeSeed: InterviewResumeSeed?
        /// 종료 신호 first-wins — 정상 종료엔 갈아탈 화면이 없어 finished 후에도 screen 이 .session 에 머문다.
        /// 늦은 두 번째 finished/aborted 를 case 가드만으로 거를 수 없어, 이 플래그가 이중 통보·재접수를 막는다.
        public var isClosing = false
        /// 모바일 데이터 사용 응답을 기다리는 중(HLT-87) — 산출물은 이미 Wi-Fi 정책으로 큐에 접수돼 있다.
        /// 응답(버튼·dismiss)이 오면 내리고 마무리한다 — 두 번 마무리하지 않게 하는 표식이다.
        var isAwaitingCellularConsent = false
        /// 모바일 데이터 업로드 확인 모달(시스템 알럿) — 셀룰러에서 면접을 마쳤을 때만 뜬다(HLT-87).
        @Presents public var cellularUploadAlert: AlertState<Action.CellularUploadAlert>?

        public init(sessionId: Int) {
            self.sessionId = sessionId
            self.resumeSeed = nil
            self.screen = .readiness(InterviewReadinessFeature.State(sessionId: sessionId))
        }

        /// 재개 진입 — **준비 화면을 거친다**(2026-11-23 개정). 이탈 사이 사용자가 카메라·마이크 권한을 껐을 수 있고,
        /// 세션으로 직행하면 그대로 녹화가 열려 영상·음성이 비어 버린다. 준비 화면이 권한을 다시 확인하고,
        /// «면접 시작하기» 탭이 이 시드로 세션을 연다. 질문 준비 폴링은 건너뛴다(confirmResume 이 이미 질문을 줬다).
        public init(sessionId: Int, resume: InterviewResumeSeed) {
            self.sessionId = sessionId
            self.resumeSeed = resume
            self.screen = .readiness(InterviewReadinessFeature.State(sessionId: sessionId, isResume: true))
        }
    }

    public enum Action: ViewAction {
        /// 준비 화면 복귀의 재개 판정 결과 — ENDED 만 처리한다(스펙 ③ 표).
        case resumeChecked(InterviewResumeCheck)
        case cellularUploadAlert(PresentationAction<CellularUploadAlert>)
        case inner(Inner)
        case screen(Screen.Action)
        case view(View)
        case delegate(Delegate)

        /// 모바일 데이터 업로드 확인 모달의 선택지(HLT-87).
        public enum CellularUploadAlert: Equatable, Sendable {
            case userTappedUseCellular
            case userTappedWaitForWiFi
        }

        /// effect 결과 — 리듀서 전용(D5).
        @CasePathable
        public enum Inner: Equatable, Sendable {
            /// 산출물 접수(Wi-Fi 정책) 뒤 망 조회 결과 — 셀룰러면 확인 모달, 아니면 곧장 마무리.
            case uploadNetworkChecked(isOnCellular: Bool)
        }

        /// 사용자 입력·생명주기 — InterviewView(코디네이터 뷰)의 send 전용(D5).
        public enum View: Equatable, Sendable {
            /// 포그라운드 복귀 — **준비 화면**의 세션이 아직 살아 있는지 묻는다(게이트는 리듀서가 건다).
            /// 세션 화면은 백그라운드 진입 때 이미 나갔으므로 여기 걸리지 않는다.
            case sceneBecameActive
        }

        /// 부모(AppFeature) 통보. 부모는 이것만 매칭한다 (D1).
        @CasePathable
        public enum Delegate: Equatable, Sendable {
            /// 면접 정상 종료(산출물 업로드 큐 접수 완료 → 홈으로) — 보고서 전환·dismiss 는 AppFeature 몫.
            case finished
            /// 면접 흐름 이탈(중단 폐기·실패 화면 X) — dismiss 는 AppFeature 몫.
            case closed
            /// 재개 재료(세그먼트·held)를 남기고 나가는 이탈 — 백그라운드 동결, 그리고 재개 준비 화면의 뒤로가기.
            /// cover 닫기·held 보존·홈 재조회는 AppFeature 몫(스펙 ③④).
            /// 복귀 판정을 기다리지 않는다: 기다리면 복귀 후 면접 화면이 잠깐 보인다(2026-08-09 개정).
            case interrupted
        }
    }

    @Dependency(\.continuousClock) var clock
    @Dependency(\.heldSessionStore) var heldSessionStore
    @Dependency(\.interviewClient) var interviewClient
    @Dependency(\.interviewReportClient) var interviewReportClient
    @Dependency(\.interviewVideoUploadQueue) var uploadQueue
    @Dependency(\.recordingClient) var recordingClient
    @Dependency(\.speechClient) var speechClient

    public init() {}

    public var body: some ReducerOf<Self> {
        Scope(state: \.screen, action: \.screen) {
            Screen.body
        }
        Reduce { state, action in
            switch action {
            case .screen(.readiness(.delegate(.startRequested))):
                // 이탈이 확정된 뒤의 시작 탭은 무시한다 — 재개 준비 화면 뒤로가기(`leaveForResumeAtHome`)·ENDED 복귀
                // 정리가 도는 동안에도 시작 버튼은 눌린다. 뚫리면 장치를 놓는 중에 세션이 열리고, 뒤따르는
                // `.interrupted` 는 아래 `!isClosing` 가드에 버려져 cover 가 안 닫힌 채 장치만 꺼진 세션이 남는다.
                guard case let .readiness(readiness) = state.screen, !state.isClosing else { return .none }
                // 재개 — 질문·누적초는 홈이 `confirmResume` 으로 받아 둔 시드다. 장부는 이미 «시작됨» 이고 누적초도
                // 들고 있어 건드리지 않는다(세션 화면이 녹화를 열 때 진행 길이를 최신으로 맞춘다).
                // 핸들은 일반 진입과 같은 이유로 시드한다(첫 프레임부터 프리뷰가 붙는다).
                if let seed = state.resumeSeed {
                    state.screen = .session(InterviewSessionFeature.State(
                        sessionId: state.sessionId,
                        resume: seed,
                        previewHandle: readiness.previewHandle
                    ))
                    return .none
                }
                // 준비 화면의 READY 페이로드(요약 질문)와 프리뷰 핸들을 세션 상태로 시드 —
                // 요약 질문은 첫 턴 재생(작업 C), 핸들은 비동기 재요청을 기다리는 동안
                // placeholder 로 떨어지는 깜빡임 방지. 재요청(onAppear)은 백스톱으로 유지된다.
                guard case let .ready(summaryQuestion) = readiness.questionPrep else { return .none }
                // 장부는 이미 온보딩 완주 때 열렸다(2026-08-21) — 여기서 하는 일은 **«시작했다» 로
                // 올리는 것**뿐이다. 이 플래그가 [이어서 진행] 의 목적지(시작 전이면 준비 화면, 시작 후면 세션)를 가른다.
                // 진행 길이는 세션 화면이 녹화를 열 때·다음 질문이 열리는 턴 경계·백그라운드 마감마다
                // 갱신한다([[interview#세션]] 동결 경로).
                //
                // 장부가 없으면(비정상) 새로 연다: 시작한 세션이
                // 장부에 없는 채로 두면 회수도 재개도 못 하는 고아가 된다.
                var held = heldSessionStore.load() ?? HeldSession(sessionId: state.sessionId, recordedSeconds: 0)
                held.hasStarted = true
                heldSessionStore.save(held)
                state.screen = .session(InterviewSessionFeature.State(
                    sessionId: state.sessionId,
                    summaryQuestion: summaryQuestion,
                    previewHandle: readiness.previewHandle
                ))
                return .none

            case .screen(.readiness(.delegate(.backRequested))):
                // 재개 준비 화면의 뒤로가기 = «잠시 나가기» — 세션이 서버에 살아 있고 장부·세그먼트가 재개 재료다.
                // 아래 폐기 경로(장부 삭제 + `discardRecording()` 이 세그먼트 원장까지 비운다)를 타면 이어 볼 영상이
                // 사라지고 홈 카드도 꺼진다. 장치만 놓고 홈으로 — 카드가 남아 다시 [이어서 진행] 할 수 있다.
                if state.resumeSeed != nil {
                    guard !state.isClosing else { return .none }
                    state.isClosing = true
                    return leaveForResumeAtHome()
                }
                // 준비 화면 뒤로가기 = 흐름 이탈이자 **세션 폐기**(Android 와 동일, 2026-11-07) — 장부를
                // 지워 홈이 «진행 중» 카드를 그리지 않게 하고, 장치만 정리하고 나간다.
                //
                // 서버엔 아무것도 보내지 않는다: 시작 전 세션을 닫는 호출이 계약에 없다(abandon 은
                // IN_PROGRESS 전용 — USER_EXIT 는 리포트 생성(= 이용권 차감)을 트리거하는 «면접 중 이탈» 전용,
                // NETWORK_DISCONNECT 는 «네트워크 단절» 전용이라 의미가 안 맞는다).
                //
                // 삭제는 effect 가 아니라 본문 동기 호출이다 — `.closed` 를 받은 AppFeature 가 홈 onAppear 를
                // 보내고 홈의 held 판정은 동기 load 라, effect 안에서 지우면 홈이 옛 값을 읽어 카드를 그린다.
                // 공용 헬퍼 `stopCaptureDevicesThenNotifyClosed` 에 넣지 않는 이유: 세션 중도 이탈(.aborted)도
                // 그걸 거치는데 그쪽 장부는 재개 재료라 남아야 한다.
                _ = heldSessionStore.clearIfHolding(state.sessionId)
                return stopCaptureDevicesThenNotifyClosed()

            case .screen(.readiness(.delegate(.prepFailed))):
                // 서버가 질문 준비를 FAILED 로 끝낸 세션(PRELOAD_FAILED) — 재시도도 재개도 없다. 장부를 남기면
                // 실패 화면을 닫은 홈이 죽은 세션을 «진행 중» 카드로 그린다(탭하면 ENDED 로 정리되긴 한다).
                _ = heldSessionStore.clearIfHolding(state.sessionId)
                state.screen = .failure(InterviewFailureFeature.State(kind: .questionPrep))
                return stopCaptureDevicesAndPlayback()

            case let .screen(.session(.delegate(.finished(ref, wrapUp)))):
                // 세션 effect 는 이 전환으로 취소되지 않는다(Scope-on-enum) — 「정지+합성」 구간에서 뒤늦은
                // 두 번째 통보가 도달할 수 있어, 이미 종료를 확정했으면 무시한다(업로드 재접수·이중 통보 방지).
                guard case .session = state.screen, !state.isClosing else { return .none }
                state.isClosing = true
                // 녹화가 없으면 망 정책을 물을 것도 없다 — 곧장 마무리한다.
                guard let ref else { return finishInterview(state: &state, allowsCellular: false) }
                // 산출물 소유권부터 큐로 넘긴다 — **기본 정책(Wi-Fi 대기)으로 먼저 접수**하고 그다음 망을 본다(HLT-87).
                // 모달을 먼저 띄우면 응답을 기다리는 동안 합성본이 녹화 보관 폴더에 남아, 그새 앱이 죽으면
                // 다음 실행의 «끝난 세션» 정리(purge)가 업로드 없이 지운다. 허락하면 큐가 정책을 올린다.
                // 전환 중 유일하게 `discardRecording()` 을 부르지 않는 경로다 — 파일은 이제 큐 것이다.
                return .run { send in
                    await uploadQueue.enqueue(ref.sessionId, ref.fileURL, wrapUp, false)
                    await send(.inner(.uploadNetworkChecked(isOnCellular: await uploadQueue.isOnCellular())))
                }

            case .inner(.uploadNetworkChecked(isOnCellular: false)):
                return finishInterview(state: &state, allowsCellular: false)

            case .inner(.uploadNetworkChecked(isOnCellular: true)):
                state.isAwaitingCellularConsent = true
                state.cellularUploadAlert = Self.cellularUploadAlert
                return .none

            case .cellularUploadAlert(.presented(.userTappedUseCellular)):
                guard state.isAwaitingCellularConsent else { return .none }
                return finishInterview(state: &state, allowsCellular: true)

            case .cellularUploadAlert(.presented(.userTappedWaitForWiFi)):
                guard state.isAwaitingCellularConsent else { return .none }
                return finishInterview(state: &state, allowsCellular: false)

            case .cellularUploadAlert(.dismiss):
                // 버튼을 거치지 않고 닫힌 경우(시스템이 알럿을 내림 등) — 기본 정책(Wi-Fi 대기)으로 마무리한다.
                // 버튼 탭도 presented 뒤에 dismiss 가 오지만 그때는 이미 표식이 내려가 있다. 그냥 두면
                // 마무리가 영영 안 돌아 로딩 모달에 갇힌다.
                guard state.isAwaitingCellularConsent else { return .none }
                return finishInterview(state: &state, allowsCellular: false)

            case .screen(.session(.delegate(.aborted))):
                // finished 와 같은 창(위 주석) — 뒤늦게 도달하면 폐기가 **큐에 넘긴 파일**을 지운다.
                guard case .session = state.screen, !state.isClosing else { return .none }
                state.isClosing = true
                return stopCaptureDevicesThenNotifyClosed()

            case let .screen(.session(.delegate(.failed(kind)))):
                // 화면 교체 전이라 case 가드만으론 «종료 확정 뒤 도착한 실패» 를 못 막는다 — isClosing 이 막는다
                // (뚫리면 실패 헬퍼의 discardRecording 이 큐에 넘긴 파일을 지운다).
                guard case .session = state.screen, !state.isClosing else { return .none }
                state.screen = .failure(InterviewFailureFeature.State(kind: kind))
                return stopCaptureDevicesAndPlayback()

            // 아래 catch-all(`case .screen, .delegate`)보다 반드시 앞 — 빠뜨려도 컴파일러가 조용히
            // 흡수해 백그라운드를 다녀와도 면접 화면이 그대로 남는 화면이 된다(경고 없음).
            case .screen(.session(.delegate(.interrupted))):
                // 동결 완료 = **즉시** 홈 경유(2026-08-09 개정). 복귀 판정(checkResume)을 기다렸다가 닫으면
                // 그 왕복 동안 동결된 면접 화면이 보인다 — 복귀 시점 보관값 검증은 홈 위에서 [[app#Cross-feature Routing]] 이 한다.
                // 여기서 닫으면 사용자가 아직 백그라운드라 전환 자체가 보이지 않는다.
                guard case .session = state.screen, !state.isClosing else { return .none }
                state.isClosing = true
                return leaveForResumeAtHome()

            case .view(.sceneBecameActive):
                // 호출 게이트(스펙 ③): **준비 화면뿐**이다(2026-08-09 개정 — 세션은 백그라운드 진입 때
                // 이미 나갔다). 세션(랩업·합성·inactive 바운스로 살아 있는 것)은 체크하지 않는다 —
                // 산 세션의 운명은 세션 자신이 정한다(ENDED 판정을 들이대면 랩업→enqueue 중이던 영상을 찢는다).
                guard !state.isClosing, case .readiness = state.screen else { return .none }
                return checkResumeEffect(sessionId: state.sessionId)

            case let .resumeChecked(check):
                // 준비 화면 전용 — RESUMABLE 이면 잃을 게 없어 그 자리를 지킨다(스펙 ③ 표).
                guard !state.isClosing, case .readiness = state.screen, !check.isResumable else { return .none }
                heldSessionStore.clear()   // 끝난 세션 — 홈 «진행 중» 판정을 끈다(스펙 ③)
                if check.status == .invalid {
                    state.screen = .failure(InterviewFailureFeature.State(kind: .speechRecognition))
                    return stopCaptureDevicesAndPlayback()
                }
                state.isClosing = true
                return stopCaptureDevicesThenNotifyClosed()

            case .screen(.failure(.delegate(.closeRequested))):
                return stopCaptureDevicesThenNotifyClosed()

            case .screen, .delegate:
                return .none
            }
        }
        .ifLet(\.$cellularUploadAlert, action: \.cellularUploadAlert)
    }

    /// 모바일 데이터 업로드 확인 모달(HLT-87) — 시스템 알럿. 기본(취소 역할)은 Wi-Fi 대기다(A-PRD 기본 정책).
    /// 판정이 «expensive»(셀룰러·개인 핫스팟)라 핫스팟 Wi-Fi 에서도 뜬다 — 문구를 «Wi-Fi 아님» 이 아니라 그 기준으로 쓴다.
    static let cellularUploadAlert = AlertState<Action.CellularUploadAlert> {
        TextState("모바일 데이터로 영상을 업로드할까요?")
    } actions: {
        ButtonState(role: .cancel, action: .userTappedWaitForWiFi) {
            TextState("Wi-Fi 연결 시 업로드")
        }
        ButtonState(action: .userTappedUseCellular) {
            TextState("모바일 데이터 사용")
        }
    } message: {
        TextState("지금은 모바일 데이터(또는 개인 핫스팟)로 연결되어 있어요. 면접 영상은 Wi-Fi에 연결되면 자동으로 업로드돼요.")
    }

    /// 정상 종료 마무리 — (허락받았으면 업로드를 모바일 데이터 허용으로 올리고) 장치를 정지한다(스펙 ①).
    /// 산출물 접수는 이미 끝났다(finished 분기). 그다음 **리포트 채점이 끝날 때까지 기다렸다가** 홈으로
    /// 통보한다(2026-08-14) — 그동안 화면은 세션의 `LoadingModal`(isFinishing)이 그대로 덮고 있어 인디케이터가 이어진다.
    private func finishInterview(state: inout State, allowsCellular: Bool) -> Effect<Action> {
        state.isAwaitingCellularConsent = false
        let sessionId = state.sessionId
        return .run { send in
            if allowsCellular {
                await uploadQueue.allowCellular(sessionId)
            }
            await recordingClient.stopPreview()
            await speechClient.stopCapture()
            await waitForReportGeneration(sessionId: sessionId)
            await send(.delegate(.finished))
        }
    }

    /// 리포트 채점 대기 — `status != .generating` 이 될 때까지(또는 상한까지) 폴링한다.
    /// 조회 실패는 «아직» 으로 본다(미생성 404 포함) — 상한 안에서 다시 묻는다. 상한을 넘으면 그냥 반환해
    /// 홈으로 보낸다: 홈 목록이 «생성 중» 상태를 그리고 리포트 화면이 폴링을 잇는다.
    /// 취소(상위 dismiss)면 즉시 빠져나온다 — 화면이 이미 없다.
    private func waitForReportGeneration(sessionId: Int) async {
        for _ in 0..<Self.reportPollLimit {
            do {
                if try await interviewReportClient.report(sessionId).status != .generating { return }
            } catch is CancellationError {
                return
            } catch {
                // 아직 — 아래 대기 후 다시 묻는다.
            }
            do {
                try await clock.sleep(for: Self.reportPollInterval)
            } catch {
                return   // 취소
            }
        }
    }

    /// 준비 화면 복귀의 재개 판정(스펙 ③) — 순수 조회 GET. 실패(오프라인 복귀)는 삼킨다:
    /// 준비 화면은 잃을 게 없어 그 자리를 지키고, 다음 복귀가 다시 묻는다.
    private func checkResumeEffect(sessionId: Int) -> Effect<Action> {
        .run { send in
            guard let check = try? await interviewClient.checkResume(sessionId) else { return }
            await send(.resumeChecked(check))
        }
    }

    /// 홈 경유 이탈(동결 세션 · 재개 준비 화면 뒤로가기) — 세그먼트는 **남긴다**(재개 재료). `discardRecording()` 을
    /// 부르지 않는 유일한 이탈 경로다. 대신 장치는 놓는다: 안 놓으면 홈에서도 카메라가 살아 «계속 보고 있다» 가 된다.
    /// 통보가 맨 끝인 건 상위 dismiss 가 이 effect 를 취소하기 때문(`stopCaptureDevicesThenNotifyClosed` 와 같은 이유).
    private func leaveForResumeAtHome() -> Effect<Action> {
        .run { send in
            // 시작 ~1초 내 백그라운드는 recordingStarted 가 동결 잠금에 먹혀 액터에 고아 녹화가
            // 남을 수 있다 — 평시엔 동결이 이미 마감해 no-op(nil), 고아면 여기서 마감돼 세그먼트가
            // 산다. stopPreview 보다 먼저인 이유: 파일 마감(moov)은 캡처세션이 도는 동안 써져야 한다.
            _ = await recordingClient.suspendRecording(nil)
            await recordingClient.stopPreview()
            await speechClient.stopCapture()
            await send(.delegate(.interrupted))
        }
    }

    /// 실패 전환 공통 — 캡처에 더해 진행 중 질문 재생도 끊는다(실패 화면 뒤에서 소리가 이어지지 않게).
    /// 진행 중 녹화가 있으면 정지·폐기한다(스펙 §① 실패 = 즉시 정지 + 파일 폐기) — 멱등이라 준비 화면 경로에선 no-op.
    private func stopCaptureDevicesAndPlayback() -> Effect<Action> {
        .run { _ in
            await recordingClient.discardRecording()
            await recordingClient.stopPreview()
            await speechClient.stopCapture()
            await speechClient.stopPlayback()
        }
    }

    /// 흐름 이탈 공통 — 정지(재생 포함) 완료 후 상위 통보. merge 로 두면 상위 dismiss 가 정지 effect 를
    /// 취소할 수 있어(작업 D: ifLet 해제 시 자식 effect 취소) 순서를 보장한다.
    /// 진행 중 녹화가 있으면 정지·폐기한다(스펙 §① BACK_EXIT = 즉시 정지 + 파일 폐기) — 준비 화면 경로에선 no-op.
    private func stopCaptureDevicesThenNotifyClosed() -> Effect<Action> {
        .run { send in
            await recordingClient.discardRecording()
            await recordingClient.stopPreview()
            await speechClient.stopCapture()
            await speechClient.stopPlayback()
            await send(.delegate(.closed))
        }
    }
}

extension InterviewFeature.Screen.State: Equatable {}
