# 사용자 사전 작성과 무중단 교체

은전한닢에 고유명사나 도메인 용어를 몇 개 추가하려면 보통 C++ `mecab-dict-index`와 원본 CSV 트리를 따로 갖춰야 하고, 받침 유무에 따른 문맥 ID나 음수 비용을 잘못 넣으면 주변 조사나 일반 형태소 분석까지 깨지곤 합니다.

`mecab-ko-zig`는 외부 컴파일러 없이 CSV/TSV에서 바로 불변 사용자 사전을 만드는 `UserDictionaryBuilder`와, 분석 요청을 멈추지 않고 사전을 교체하는 `RuntimeModel`을 내장하고 있습니다. 기존 `mecab-dict-index`로 빌드해 둔 `.dic` 파일도 그대로 읽을 수 있습니다.

## CSV/TSV 작성 형식

UTF-8 인코딩(선두 BOM 자동 제거), `LF`/`CRLF` 줄바꿈, RFC 4180 쌍따옴표 인용(`"..."`, 내부 따옴표는 `""`)을 지원합니다. 빈 줄과 `#`으로 시작하는 주석 줄은 기본적으로 건너뛰며, CSV(`importCsv`)는 쉼표(`,`), TSV(`importTsv`)는 탭(`\t`)으로 열을 나눕니다. 출력 포맷이 깨지지 않도록 표면형과 자질 필드 안에 `NUL`, 탭, 개행 문자는 넣을 수 없습니다.

### 간편 형식 (1 ~ 4열)

일반적인 고유명사나 복합명사는 문맥 ID 없이 1~4열로 적으면 됩니다.

- 1열 (`표면형`): 품사는 기본값(`NNP`), 받침(`T`/`F`)과 단어 비용은 자동 계산됩니다.
- 2열 (`표면형,품사`): 품사 태그를 직접 지정합니다. 시스템 사전에 실제로 있는 품사인지 확인합니다.
- 3열 (`표면형,품사,비용`): `-32768..32767`(`i16`) 범위의 단어 비용을 지정합니다. 비워 두면 기본 비용이 들어갑니다.
- 4열 (`표면형,품사,비용,복합어분해`): 검색 색인용 `Compound` 분해 표현식을 넣습니다. `판교+테크노+밸리`처럼 표면만 적으면 각 조각이 `NNG`로, `한글/NNP+검색+엔진`처럼 적으면 지정한 품사로 들어갑니다.

```csv
# 간편 사용자 사전 예시
판교테크노밸리
티맵모빌리티,NNP
한글검색엔진,NNP,800,한글/NNP+검색+엔진
"복합,표면",NNG,900
```

### MeCab-ko 12열 호환 형식

기존 은전한닢과 같은 `표면형,좌문맥ID,우문맥ID,단어비용,품사,의미부류,종성유무,읽기,타입,첫품사,끝품사,표현식` 12열 형식도 그대로 받습니다.

좌·우 문맥 ID와 비용을 모두 채운 행은 시스템 사전의 문맥 차원 범위와 종성(`T`/`F`/`*`), 타입(`*`/`Compound`/`Inflect`/`Preanalysis`), 분해 표현식이 서로 맞는지 검증합니다. 은전한닢 `user-dic`처럼 문맥 ID와 비용 칸을 비워 둔 12열(`대우,,,,NNP,*,F,대우,*,*,*,*` 또는 활용형 `해,,,,VV+EC,*,F,해,Inflect,VV,EC,하/VV/*+아/EC/*`)도 그대로 쓸 수 있으며, 시스템 사전에서 추출한 `SystemProfile`이 좌·우 문맥 ID와 기본 비용을 채워 줍니다.

### 문맥 ID, 받침, 기본 비용 결정 기준

외부 `.def` 설정 파일을 따로 들고 다닐 필요 없이, 로드된 `sys.dic`을 한 번 스캔(`SystemProfile`)해 `(품사, 의미부류, 종성)` 조합별 최빈 좌·우 문맥 ID와 `pos_id`를 뽑아 씁니다. 원본 `pos-id.def` 규칙(`Compound → 1`, `Preanalysis → 3`, `Inflect → 첫품사 ID`)을 그대로 따르므로 C++ `mecab-dict-index`로 빌드한 사전과 같은 분석 결과가 나옵니다.

받침(`T`/`F`)은 마지막 글자가 한글 음절(`가..힣`)이면 종성 유무로 계산하고, 숫자는 한국어 발음 기준(`0, 1, 3, 6, 7, 8 → T` / 나머지 `F`), 영문 알파벳은 `L, M, N, R → T` / 나머지 `F`로 판별해 뒤에 오는 조사(`은/는`, `이/가`, `을/를`)가 자연스럽게 붙도록 합니다.

사용자 사전에 `-10000` 같은 과한 음수 비용을 일괄로 주면 주변의 정상 형태소 경계까지 무너지는 경우가 많아서, 기본 비용은 글자 수에 따라 `1자 2500`, `2자 1600`, `3자 900`, `4자 이상 400`을 씁니다. 표면형·문맥·비용·자질이 완전히 같은 중복 행은 하나로 합치고(`.deduplicate`), 품사나 비용, 분해 정보가 다른 동형이의어는 입력 순서대로 모두 남깁니다.

## Zig 코드에서 빌드하고 저장하기

사용자 사전을 여러 번 빌드하는 프로세스라면 `SystemProfile`을 한 번만 만들어 재사용하는 편이 낫습니다.

```zig
var profile = try ko.SystemProfile.init(allocator, &system_dict);
defer profile.deinit();

var builder = ko.UserDictionaryBuilder.initWithProfile(allocator, &profile, .{});
defer builder.deinit();

var diag: ko.user_dictionary.Diagnostic = .{};
builder.importCsv("판교테크노밸리\n한글검색엔진,NNP,700,한글/NNP+검색+엔진\n", &diag) catch |err| {
    if (diag.reason != .none) {
        std.debug.print("line {d}, col {d}: {s}\n", .{ diag.line, diag.column, diag.reason.message() });
    }
    return err;
};
try builder.addEntry(.{ .surface = "티맵모빌리티", .pos = "NNP" });

// 1) 파일 저장 없이 메모리 내 불변 Dictionary로 바로 빌드
var mem_user = try builder.build(allocator, &diag);
defer mem_user.deinit();

// 2) 디스크 저장·mmap 재로딩용 MKZFST01 이미지로 직렬화
const image = try builder.encode(allocator, &diag);
defer allocator.free(image);

var prepared = try ko.PreparedUserDictionary.load(allocator, image);
defer prepared.deinit();
try prepared.validate(&system_dict);
```

## 런타임 무중단 교체와 멀티테넌트 구성

사전이 고정된 프로그램은 `CandidateModel`과 `Analyzer`를 직접 쓰면 됩니다. 이 경로에는 런타임 관리용 동기화 비용이 전혀 들어가지 않습니다.

서비스 도중 사용자 사전을 교체하거나 테넌트별로 사전을 나눠 써야 할 때는 `RuntimeModel`을 씁니다. 분석 내부 루프에는 락이나 원자 연산을 넣지 않고, 요청 시작(`acquire`)과 종료(`release`) 시점에만 불변 세대 스냅샷의 참조 카운트를 증감합니다.

```zig
const shared: ko.runtime_model.SharedAssets = .{
    .system = &system_dict,
    .unknown = &unknown_dict,
    .characters = &characters,
    .costs = &costs,
};

// 공통 사전은 빌려 쓰고(borrowed), 테넌트 전용 사전은 소유권을 넘김(owned_prepared)
var tenant_a = try ko.RuntimeModel.init(allocator, shared, .{
    .layers = &.{
        .{ .borrowed = common_dic.ptr() },
        .{ .owned_prepared = tenant_a_v1 },
    },
}, .{});
defer tenant_a.deinit();

// 워커 스레드: 요청 경계에서만 리스를 잡음
{
    var lease = tenant_a.acquire();
    defer lease.release();
    const result = try analyzer.analyze(lease.model(), input_text);
    // result의 자질 문자열은 이 세대 사전을 가리키므로,
    // 결과를 다 쓰거나 snapshot()으로 복사한 뒤 lease.release()가 호출되어야 합니다.
    _ = result;
}

// 관리 스레드: 새 사전을 검증한 뒤 원자적으로 세대 교체
_ = try tenant_a.replace(.{
    .layers = &.{
        .{ .borrowed = common_dic.ptr() },
        .{ .owned_prepared = tenant_a_v2 },
    },
});
```

교체 도중 검증이나 메모리 할당이 실패하면 새로 넘긴 사전만 정리되고 기존 활성 사전은 그대로 유지됩니다. 교체가 성공하면 이후 요청은 새 세대를 쓰고, 이미 진행 중이던 요청은 기존 세대로 끝까지 분석을 마친 뒤 마지막 리스가 반납될 때 이전 세대 자원이 회수됩니다.

실행 가능한 전체 예제는 [`examples/consumer/hotswap_multitenant.zig`](../examples/consumer/hotswap_multitenant.zig)에 있습니다.
