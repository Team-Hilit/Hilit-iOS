# MyPage 도메인

마이페이지(Part5). 프로필·계정, 포트폴리오 한 개, 지난 면접 리포트 목록을 한 화면에 모은다. Client 4종(auth·interview·portfolio·user Interface)을 주입해 실서버로 선다. 진입 조회는 병렬 3콜 한 방 — 부분 성공 없이 통으로 서거나 알럿+재시도. 화면 밖 동선은 전부 `delegate`.

## 흐름
`MyPageFeature`(타입 선언) + `MyPageReducer`(리듀서 본문 — 파일 길이 한도를 넘어 갈랐다, GuestFeedback 선례) + `MyPageView` + `MyPageModalCard`(모달 카드 층). Action 3분류 — [[architecture#핵심 결정 (Trade-off 기록)#D5. Reducer Action 3분류]]. 도메인 내부 화면 전환은 없다(단일 스크롤 화면 + 모달).

세 덩어리로 읽는다: ① 프로필·계정 카드 ② «내 포트폴리오» ③ «내 면접 리포트» 목록. ①은 조회값을 그대로 그리고 ②·③ 만 화면 자체의 상태를 갖는다 — 포트폴리오는 `Portfolio` enum(empty·uploading·uploaded·registered·failed) 하나가 판 생김새를 통째로 바꾸고, 리포트는 `expandedReportIDs` 집합이라 여러 줄을 동시에 펼쳐 둘 수 있다(홈 위젯②와 같은 규칙 — 재조회 때는 사라진 세션의 펼침만 버린다). 리포트가 한 줄도 없으면 목록 대신 빈 판 한 장이고, 이렇게 내용이 짧을 때 «회원탈퇴» 는 화면 바닥에 붙는다 (MyPage_Report_empty).

서버 응답 → 화면 값 변환은 `MyPageFeature+Mapping.swift` 가 표시 규칙의 **단일 소스**다 — 제목 조립, «삭제된 포트폴리오»·«생성 실패» 태그, 날짜·시각·용량 포맷이 전부 여기서 나온다.

## 포트폴리오 한 달 한 번 규칙
포트폴리오 **교체**와 **삭제**가 각각 한 달에 한 번이다 — 교체는 재업로드가 READY 로 끝난 시점에, 삭제는 READY 포폴을 지운 시점에 소진되고 매월 1일(서버 시간) 리셋된다(계정 단위 — 포폴 유무와 무관). 가능 여부·다시 가능한 날짜는 서버 목록 값 `State.availability`(`PortfolioAvailability` → [[api#Portfolio]])가 단일 소스다. 지워도 지난 리포트는 남는다.

게이트는 둘이다. **업로드**는 교체 기회를 먼저 본다 — 소진이면 빈 판(삭제 후)에서 눌러도 피커 대신 `replaceBlocked` 모달이다(버튼은 활성 유지, HLT-113). **삭제**는 진행 중 면접 → 삭제 기회 순으로 막는다(`deleteBlocked(.interviewInProgress | .monthlyLimit)`, HLT-107 — Android 와 같은 게이트). 등록 판의 교체도 «READY 삭제 → 등록» 이라 삭제 기회가 없으면 같은 삭제 한도 모달이다. 목록 값으로 먼저 막고, 놓친 건 서버 409(`REPLACEMENT_LIMIT_EXCEEDED`·`DELETE_LIMIT_EXCEEDED`·`PORTFOLIO_DELETE_BLOCKED_BY_INTERVIEW`)가 같은 모달로 닿은 뒤 진입 조회로 가용성을 다시 맞춘다. 교체 한도 거절은 실패 판·«아직 다시 업로드할 수 있어요!» 말풍선(반대 안내)으로 가지 않는다.

모달은 `Modal` enum 하나로 닫아 동시 표출을 타입으로 막는다(`.hilitModal(item:)` 규칙). 케이스는 사유만 싣고, 횟수·날짜는 카드(`MyPageModalCard`)가 `availability` 를 읽어 그린다 — 모달이 떠 있는 동안 재조회가 와도 같은 값을 보고, «다음 달 1일» 같은 날짜를 지어내지 않는다(HLT-106 — 서버 날짜가 없으면 날짜 없는 문구). 삭제 계열 안내줄은 «삭제 후 이번 달 재업로드 가능 여부» 고지다 — 지웠다가 이번 달 안에 못 올리는 상황을 미리 알리는 게 이 줄의 존재 이유다.

등록된 파일 카드를 탭하면 PDF 를 연다 — `fileURL` 로 presigned URL 을 발급받아 Safari 시트에 띄운다. URL 이 10분짜리라 State 에 들고 있지 않고 탭할 때마다 새로 받는다. 카드를 Button 으로 감싸지 않는 건 안의 X(삭제)가 중첩 버튼에 삼켜지기 때문이다.

삭제 성공은 낙관 갱신하지 않고 진입 조회를 통째로 다시 돌린다 — 포폴 칸·재업로드 가용성뿐 아니라 리포트 행의 «삭제된 포트폴리오» 태그까지 함께 바뀌기 때문이다.

업로드는 한 줄기다 — 고른 PDF 를 `PortfolioFileReader` 로 먼저 읽어 20MB·30쪽·암호를 클라에서 거르고(선검증은 UX 용 빠른 차단, 최종 판정은 서버 실측), **교체면 기존 포폴을 지운 뒤** `register` 한다. 계정당 1개 제한(`PORTFOLIO_ALREADY_EXISTS`) 때문에 삭제가 앞서야 하지만, 파일을 확정하기 전에 지우면 피커를 취소했을 때 멀쩡한 포폴만 사라진다 — 그래서 순서가 «선택 → 선검증 → 삭제 → 등록» 이다. 접수(202 PROCESSING)부터는 3초 간격 `status` 폴링이고, 진행 바는 실측 진행률이 아니라 단계 마커 0.3(등록 중) → 0.7(폴링 중)다(온보딩 S2 와 같은 값).

끝나는 길은 셋이다. **READY** 는 낙관 전이 대신 진입 조회를 통째로 다시 돌린다 — 교체 기회 소진·가용성은 서버가 안다(삭제와 같은 정합 논리). **실패**(선검증·삭제·등록·폴링 어디서든)는 사유를 나르지 않고 고정 안내 실패 판 + 말풍선으로 닫는다 — 이때 서버 점유 id(`uploadServerID`)는 지우지 않는다. 서버엔 앞 포폴이 그대로일 수 있어, 실패 판에서 «다시 올리기» 할 때 그 id 를 먼저 지우고 등록해야 `PORTFOLIO_ALREADY_EXISTS` 로 되받아치는 루프에 안 빠진다(정리 삭제는 404 를 무시한다). **X(취소)** 는 폴링을 끊고 **서버 접수분까지 지운 뒤** 재조회한다 — 로컬만 비우면 다음 조회에서 PROCESSING 이 되살아난다. 그 재조회가 늦게 도착했는데 이미 새 업로드가 시작됐으면 버린다(완료 시 스스로 재조회한다). 반대로 진입 조회가 PROCESSING 을 받으면(다른 화면에서 올린 건이라도) 그 자리에서 폴링을 이어받아 완료를 따라잡는다.

## 주의사항
확장할 때 따라야 할 규칙.
- Feature 는 Interface 를 두지 않는 **단일 모듈**이다(D3). Reducer/View 는 `Sources/` 에. → DocC `FeatureInterface`
- 의존은 `DomainAuth`·`DomainInterview`·`DomainPortfolio`·`DomainUser` 의 **Interface 만**이다. 리포트 목록은 `InterviewClient.reportList` 로 받으므로 단건 조회용 `DomainInterviewReport` 는 이 화면 밖이다.
- 화면 밖으로 나가는 네 동선(리포트 열기·지인 피드백·로그아웃·회원탈퇴)은 전부 `delegate` 다. 직접 import 금지 — 조립은 AppFeature. → [[app#Cross-feature Routing]]
- **파일 선택기는 이 동선에 없다** — `fileImporter` 를 화면에 직접 달아 업로드 진입 3곳(빈 판·«다시 올리기»·교체 확인)이 같은 자리로 모인다(온보딩 S2 와 같은 방식). 부모가 받아 줄 게 없으니 delegate 로 올릴 이유도 없다.
- 로그아웃·탈퇴는 API·로컬 세션 정리까지 끝낸 뒤 **완료형**(`loggedOut`/`withdrawn`)으로 올린다. 면접 로컬 데이터(보관값·draft)는 마이페이지가 아니라 AppFeature 가 걷는다 → [[app#계정 로컬 정리]]. 탈퇴는 진행 중 면접이면 알럿으로 먼저 막고, 아니면 확인 알럿을 한 번 거친다. 로그아웃도 «로그아웃» 탭이 바로 끊지 않고 확인 모달(`Modal.logoutConfirm`)을 먼저 띄운다 — 실제 호출은 모달 확인 버튼에서 일어난다.
- AppFeature 가 홈 내비바 프로필로 present 하고, 닫으면 홈을 다시 태운다(포폴이 바뀌었을 수 있다). 완료형 `loggedOut`/`withdrawn` 은 루트를 로그인으로 되돌린다. 리포트 열기·지인 피드백은 2026-08-10 배선 완료 — 마이페이지를 **덮는** 리포트 커버로 열리고(닫으면 목록으로 복귀), 지인 피드백은 링크 생성 화면 직행이다 → [[app#Cross-feature Routing]].
- 시안의 모달 버튼 라벨이 «버튼1 / 버튼2» 플레이스홀더라 카피가 임시다. 확정되면 `MyPageModalCard` 만 고친다.
