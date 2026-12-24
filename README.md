# mecab-ko-zig

은전한닢(`mecab-ko`, `mecab-ko-dic`) 사전과 연접 비용을 그대로 쓰는 순수 Zig 한국어 형태소 분석기입니다.

한국어 검색이나 텍스트 파이프라인에서 은전한닢을 쓰다 보면 C++ 라이브러리 빌드·링크를 계속 챙겨야 하고, 프로세스마다 사전이 차지하는 메모리도 적지 않습니다. 운영 중인 서비스에 신조어나 도메인 용어 몇 개를 넣으려 해도 외부 `mecab-dict-index`를 따로 돌려 바이너리를 만들고 프로세스를 재시작해야 하는 점이 늘 번거로웠습니다.

`mecab-ko-zig`는 원본 은전한닢과 동일한 분석 결과(표면형, 품사, 8열 자질 문자열, 연접 비용, 동점 선택 순서, UTF-8 바이트 위치)를 유지하면서 이런 부담을 없애려고 만들었습니다.

- 사전 컴파일부터 분석 런타임까지 C/C++, Python, `make` 의존성이 전혀 없는 100% 순수 Zig 구현입니다.
- 원본 Darts 트라이 대신 바이트 FST와 한글 첫 음절 테이블, 읽기 전용 `mmap` 사전 형식(`MKZFST01`)을 써서 메모리를 절반 가까이 덜 쓰고 더 빠르게 분석합니다.
- CSV/TSV 텍스트에서 바로 사용자 사전을 빌드할 수 있고, 분석을 멈추지 않은 채 런타임에 사용자 사전을 교체할 수 있습니다.
- 코어 분석기 위에 검색 색인용 복합어·활용형 분해(`none` / `discard` / `mixed` 위치 그래프)와 품사·문장부호·한자 독음 필터가 분리되어 있습니다.

N-best 다중 경로 출력과 CRF 사전 학습기는 구현하지 않았습니다. 이미 학습된 은전한닢 사전을 가볍게 실행하고 사용자 사전을 편하게 운영하는 데 집중합니다.

## 시작하기

### CLI 준비와 실행

Zig `0.17.1`만 설치되어 있으면 됩니다. `zig build prepare`를 실행하면 CLI 실행 파일을 빌드한 뒤, 공식 `mecab-ko-dic` 원본 아카이브를 내려받아 SHA-256을 확인하고 메모리에서 바로 `MKZFST01` 준비 사전으로 컴파일해 `zig-out/` 아래에 설치합니다.

```sh
# CLI 빌드 + 공식 사전 다운로드·SHA-256 검증·순수 Zig 컴파일 설치
zig build prepare -Doptimize=ReleaseSafe

# 단문 분석 (기본 MeCab 포맷)
zig-out/bin/mecab-ko-zig --text '아버지가 방에 들어가신다.'

# 줄 단위 스트리밍 JSONL / 공백 분절(wakati) 출력
printf '한국어 형태소 분석기\n판교테크노밸리로 출근한다\n' | \
  zig-out/bin/mecab-ko-zig --lines --format json
zig-out/bin/mecab-ko-zig --input article.txt --format wakati
```

다른 머신에 복사해 쓸 단독 배포 압축 파일이 필요하면 `-Dbundle` 옵션을 붙여 실행 파일과 준비된 사전, 라이선스 문서를 한 번에 묶을 수 있습니다.

```sh
zig build prepare -Doptimize=ReleaseSafe -Dbundle=build/mecab-ko-zig.tar.gz
```

자주 쓰는 CLI 옵션은 다음과 같습니다(전체 목록은 `mecab-ko-zig --help`).

- `-d, --dictionary DIR`: 사전 디렉터리 지정 (생략 시 실행 파일 기준 `../share/mecab-ko-zig/dictionary`)
- `--trusted-dictionary DIR`: 미리 검증해 설치한 불변 `MKZFST01` 디렉터리를 재스캔 없이 `mmap`으로 바로 열기
- `-u, --user-dictionary FILE`: 컴파일된 사용자 사전(`.mkz` 또는 원본 MeCab `.dic`) 연결
- `--format mecab|wakati|json`: 출력 형식 선택 (`--lines`와 함께 쓰면 한 줄씩 즉시 flush)
- `--max-input-bytes N`, `--wide-cost`: 문서당 입력 한도(기본 16 MiB) 조정 및 초장문 단일 문서의 누적 비용 상한 해제

종료 코드는 정상 `0`, 입출력·사전·분석 오류 `1`, 명령행 인자 오류 `2`입니다.

사용자 사전이나 커스텀 원본 사전도 `mecab-ko-zig-prepare`로 바로 컴파일합니다. 표면형만 적어도 받침 유무에 맞는 조사 연결 문맥과 기본 비용을 시스템 사전에서 찾아 채우며, 덮어쓰기 사고를 막기 위해 `--output`은 항상 새 경로여야 합니다.

```sh
cat > terms.csv <<'CSV'
판교테크노밸리
티맵모빌리티,NNP
한글검색엔진,NNP,700,한글/NNP+검색+엔진
CSV

zig-out/bin/mecab-ko-zig-prepare \
  --user-csv terms.csv \
  --system-dictionary zig-out/share/mecab-ko-zig/dictionary \
  --output terms.mkz

zig-out/bin/mecab-ko-zig -u terms.mkz --text '판교테크노밸리에서 한글검색엔진을 테스트했다.'
```

### Zig 코드에서 라이브러리로 쓰기

독립 프로젝트에서 `mecab_ko` 모듈을 가져다 쓰는 예제는 [`examples/consumer/`](examples/consumer/README.md)에 있습니다. 사전과 `CandidateModel`은 프로세스에 한 번 띄워 여러 스레드가 읽기 전용으로 공유하고, `Analyzer` 워커만 스레드마다 하나씩 두어 재사용하면 됩니다.

```zig
const std = @import("std");
const ko = @import("mecab_ko");

pub fn analyzeSample(
    allocator: std.mem.Allocator,
    system: *const ko.Dictionary,
    unknown: *const ko.Dictionary,
    characters: *const ko.Characters,
    costs: *const ko.Costs,
) !void {
    var builder = try ko.UserDictionaryBuilder.init(allocator, system, .{});
    defer builder.deinit();
    try builder.importCsv("판교테크노밸리\n한글검색엔진,NNP,700,한글/NNP+검색+엔진\n", null);

    var user_dict = try builder.build(allocator, null);
    defer user_dict.deinit();

    var model = try ko.CandidateModel.initWithAssets(allocator, .{
        .system = system,
        .users = &.{&user_dict},
        .unknown = unknown,
        .characters = characters,
        .costs = costs,
    }, .{});
    defer model.deinit();

    var analyzer = ko.Analyzer.init(allocator);
    defer analyzer.deinit();
    const res = try analyzer.analyze(&model, "판교테크노밸리의 한글검색엔진");

    // 검색 색인용 복합어 분해 그래프가 필요할 때만 연결
    var structured = ko.StructuredWorker.init(allocator);
    defer structured.deinit();
    const graph = try structured.build(res, .mixed);
    _ = graph;
}
```

운영 중 사용자 사전을 무중단으로 갈아끼우거나 멀티테넌트 사전을 구성하는 방법은 [`docs/USER_DICTIONARY.md`](docs/USER_DICTIONARY.md)에, 메모리 대여 수명과 복합어 분해·품사 필터 규칙은 [`docs/LIBRARY.md`](docs/LIBRARY.md)에 정리해 두었습니다.

## 성능과 메모리

같은 사전(`mecab-ko-dic 2.1.1-20180720`)과 같은 문장으로 원본 C++ `mecab-ko 0.996-ko-0.9.2`(`-O2`)와 `mecab-ko-zig`(`ReleaseFast`)를 비교한 실측값입니다.

| 측정 항목 | 환경 및 입력 | 결과 |
|---|---|---|
| 기본 분석 처리율 (Apple M1) | 30,000문장, 토큰·자질 전체 소비 | 원본 C++ 대비 **1.51x** |
| 상주 / 최대 메모리 (Apple M1) | 위와 동일 (`MKZFST01` `mmap` 대여) | `99.1 → 53.7 MiB` (Peak `54.4 MiB`) |
| 기본 분석 처리율 (AMD EPYC 9V74) | 한국어 위키백과 30,000문서 (16 MiB) | 원본 C++ 대비 **1.73x** (`18.18s → 10.50s`) |
| CSV 사용자 사전 빌드 (Apple Silicon) | 1,000 / 10,000 / 100,000단어 인메모리 빌드 | `0.95 ms` / `9.8 ms` / `112 ms` |
| 사용자 사전 연결 오버헤드 | 10,000단어 연결, 등록어가 없는 일반 문장 20,000건 | 기본 경로 대비 `-2.7%` |
| 멀티테넌트 메모리 | 시스템 사전 1벌 공유 + 테넌트 모델 100개 | 테넌트 모델 1개당 추가 `6.7 KiB` |

로컬 환경에서도 아래 명령으로 기본 처리량과 사용자 사전 빌드·조회 비용을 바로 측정할 수 있습니다(결과는 `build/reports/benchmark.json`에 기록됩니다).

```sh
zig build prepare -Doptimize=ReleaseFast
zig build bench -Doptimize=ReleaseFast -- --sentences 20000 --rounds 5
```

## 테스트

포맷 검사, 코어 단위·동시성·전 할당 지점 OOM 테스트, CLI 자식 프로세스 파이프·스트리밍 계약 테스트가 모두 `zig build test` 하나로 실행됩니다. 컴파일된 사전(`.dic`, `.mkz`, `.bin`)이나 다운로드 아카이브는 커밋하지 않습니다.

```sh
zig fmt --check build.zig src cli examples
zig build test -Doptimize=ReleaseSafe
```

## 라이선스

이 저장소의 코드와 문서는 [`BSD-3-Clause`](LICENSE) 라이선스를 따릅니다. 원본 MeCab-ko 엔진에서 이식·참고한 구조는 원본 [`COPYING`](third_party/licenses/mecab-ko/COPYING)이 허용한 GPL / LGPL / BSD 세 가지 선택지 중 BSD-3-Clause 조건을 택해 원 저작권(Taku Kudo, Nippon Telegraph and Telephone Corporation)을 보존합니다.

별도로 내려받아 컴파일하는 `mecab-ko-dic` 사전 데이터는 **Apache License 2.0**을 따릅니다. 원본 해시와 라이선스 전문은 [`THIRD_PARTY.md`](THIRD_PARTY.md)와 [`sources.lock.json`](sources.lock.json)을 참고해 주세요.
