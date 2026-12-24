# 라이브러리 사용 규칙과 검색 계층 안내

코어 라이브러리(`src/`)는 파일시스템이나 표준 입출력에 의존하지 않고 메모리 슬라이스와 호출자가 넘긴 `std.mem.Allocator`만 다룹니다. 모든 토큰 위치(`Span`)는 유니코드 정규화를 거치지 않은 원문 UTF-8 바이트의 반열린 구간 `[start, end)`입니다.

## 메모리 소유권과 결과 뷰의 수명

사전과 자산 타입(`Dictionary`, `PreparedDictionary`, `PreparedUserDictionary`, `Characters`, `Costs`)은 이름에 소유권 규칙이 드러나 있습니다.

- `init`, `PreparedUserDictionary.load`: 넘겨준 바이트를 내부 버퍼로 복사한 뒤 검증합니다. 초기화 직후 원본 버퍼를 지워도 되며, 다 쓴 뒤 `deinit()`을 호출합니다.
- `initOwned`: 호출자가 할당한 버퍼의 소유권을 함수 진입 즉시 넘겨받습니다. 초기화 도중 에러가 나더라도 라이브러리가 해제하므로 호출자가 다시 `free`하면 안 됩니다.
- `initBorrowed`, `loadBorrowed`, `initMappedTrustedBorrowed`: 자질 문자열이나 FST·행렬 바이트를 복사하지 않고 외부 메모리(`mmap` 등)를 직접 가리킵니다. 이 사전을 쓰는 `CandidateModel`, `RuntimeModel`, 워커, 활성 `ModelLease`, 분석 결과 뷰를 모두 정리한 뒤 맨 마지막에 매핑을 닫아야 합니다. 매핑 중인 파일을 제자리에서 덮어쓰거나 `truncate`하면 안 되며, 디스크 파일을 갱신할 때는 항상 새 파일에 기록해 검증한 뒤 원자적 `rename`으로 교체해야 합니다.

워커(`Analyzer`, `StructuredWorker`, `FilterWorker`, `CandidateWorker`, `Worker`)는 내부에 재사용 버퍼를 들고 있으므로 스레드마다 따로 둡니다. `analyze()`, `build()`, `apply()`가 돌려주는 결과는 입력 텍스트와 사전 자질, 워커 버퍼를 빌려 쓰는 뷰입니다. 같은 워커에서 다음 요청이나 `reset()`, `deinit()`을 호출하면 직전 결과 뷰는 성공·실패와 상관없이 바로 무효화됩니다. 워커를 재사용하거나 `ModelLease`를 반납한 뒤에도 결과를 보관해야 할 때는 `snapshot(allocator)`으로 독립 복사본(`OwnedAnalysis`, `OwnedStructuredResult`, `OwnedFilterResult`)을 만들어 두면 됩니다.

워커의 `reset()`은 이미 늘어난 내부 배열 용량을 유지해 다음 요청에서 재할당을 피합니다. 수십 MiB짜리 큰 문서를 처리한 뒤 그 워커가 잡은 메모리를 운영체제에 돌려주려면 워커를 `deinit()`하고 새로 만들면 됩니다.

## 검색용 복합어 분해와 위치 그래프 (`StructuredWorker`)

검색 색인에서는 복합명사(`사과나무`)를 통째로도 찾고 `사과`, `나무`로도 찾아야 하며, 구문 검색(phrase query)을 위해 위치 그래프도 맞아야 합니다. `StructuredWorker`는 one-best 결과의 8열 자질 문자열(`Compound`, `Inflect`, `Preanalysis`)을 해석해 이 그래프를 생성합니다.

분해 표현식은 `+`로 나눈 뒤 각 조각의 뒤쪽 `/` 두 개를 기준으로 `형태소/품사/의미부류`를 자르므로 형태소 표면에 `/`가 들어 있어도 깨지지 않습니다. 자식 형태소의 원문 바이트 `span`은 단순 복합어(`Compound`) 조각들을 이어 붙인 바이트가 원문 표면형과 정확히 일치할 때만 채웁니다. `했 → 하/VV + 았/EP`처럼 음운이 축약된 활용형(`Inflect`)이나 표기가 바뀐 경우에는 바이트 위치를 억지로 추측하지 않고 자식 `span`을 `null`로 두며, `parent_span`으로 원래 어절 범위를 가리킵니다.

`DecompoundMode`에 따라 나가는 토큰 구성이 달라집니다.

- `.none`: 분해하지 않고 원래 표면형만 내보냅니다(`position_length = 1`).
- `.discard`: 분해 형태소가 있으면 원래 복합어는 빼고 자식 형태소들만 순서대로 내보냅니다.
- `.mixed`: 원래 복합어를 `position_length = N`으로 먼저 내보내고, 같은 시작 위치(`position_increment = 0`)에서 분해 형태소 경로를 나란히 내보냅니다. 예를 들어 `사과나무는`을 `.mixed`로 만들면 `(position, increment, length)`가 `사과나무 (0, 1, 2)`, `사과 (0, 0, 1)`, `나무 (1, 1, 1)`, `는 (2, 1, 1)`이 되고 전체 `position_count`는 `3`이 됩니다.

## 품사·문장부호·한자 독음 필터 (`FilterWorker`)

`FilterWorker`는 `StructuredWorker` 결과에서 색인에 불필요한 품사나 기호를 걸러내고 한자어를 한글 독음으로 치환합니다. 기본값(`FilterOptions{}`)은 원본 그래프를 그대로 통과시킵니다.

- 품사 필터(`pos_keep`, `pos_stop`, `pos_match`): 태그 대소문자를 구분하며 두 목록에 동시에 걸리면 `pos_stop`이 우선합니다. `.exact`는 품사 문자열 전체를 비교하고, `.any_component`는 `VV+EP`처럼 `+`로 묶인 복합 품사에서 구성 태그 중 하나라도 일치하면 매칭합니다.
- 문장부호 제거(`punctuation`): 문자 모양이 아니라 사전 품사 태그를 기준으로 걸러냅니다. `.discard`는 `SF`, `SP`, `SS`, `SSO`, `SSC`, `SE`, `SO`를 빼고, `.discard_and_symbols`는 `SY`(기호·이모지 등)까지 함께 뺍니다. 사용자 사전에 `C++`를 `NNP`로 등록해 두었다면 기호 필터에 잘리지 않고 남습니다.
- 한자 독음 치환(`reading = .dictionary`): 부모 토큰(`part_index == null`)의 사전 자질에 유효한 독음(`*`나 빈 값이 아닌 문자열)이 있으면 `term.text`만 독음으로 바꿉니다. 하이라이트용 원문 바이트 `span`은 그대로 남기며, 분해된 자식 형태소에는 부모 전체 독음을 임의로 쪼개 넣지 않습니다.

중간 토큰이 필터로 제거되더라도 살아남은 토큰들의 절대 `position`과 부모 `position_length`, 전체 `position_count`는 유지하고 `position_increment` 간격만 다시 계산합니다.

## 입력 한도와 원본 C++ 엔진과의 경계 차이

정상적인 UTF-8 한국어 문장에서는 원본 `mecab-0.996-ko-0.9.2`(동점 경로 선택 순서 포함)와 똑같은 결과를 내지만, 원본 C++ 코드에서 버퍼 밖 읽기나 정수 잘림이 일어날 수 있는 경계 입력은 명시적 에러로 막습니다.

| 항목 | 동작 |
|---|---|
| 깨진 UTF-8 / `U+FFFF` | 요청 시작 시 `InvalidUtf8` / `UnsupportedScalar` 반환 (이모지 등 4바이트 문자는 원본과 같이 `DEFAULT` 범주로 정상 처리) |
| 후보 최대 길이 | 앞 공백을 포함한 `rlength` 65,535바이트 초과 시 `CandidateLengthExceeded` 반환, 65,535바이트 창 끝에 걸친 멀티바이트 문자는 온전한 문자 경계까지만 탐색 |
| 한 위치의 접두사 매칭 수 | 사전 하나당 서로 다른 매칭 길이 512개 초과 시 `PrefixLimitExceeded` 반환 |
| 사용자 사전 동형이의어 | 동일 표면형당 최대 255개 (초과 시 `TooManyHomographs`) |
| 누적 경로 비용 한도 | 기본 `analyze()`는 원본 MeCab 양수 상한(`2147483647`) 도달 시 `PathCostLimitExceeded` 반환. 책 한 권처럼 긴 문서를 자르지 않고 분석할 때는 `i64` 전체 범위를 쓰는 `analyzeWide()`(CLI `--wide-cost`)를 사용 |
