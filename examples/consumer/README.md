# 외부 Zig 프로젝트 연동 예제

이 디렉터리는 저장소 루트와 분리된 자체 `build.zig`와 `build.zig.zon`을 가진 독립 패키지 소비자 예제입니다. 내부 파일 경로를 직접 참조하지 않고 공개 `mecab_ko` 모듈만 가져다 씁니다.

두 가지 실행 예제가 들어 있습니다.

- [`main.zig`](main.zig): 시스템 사전을 읽어 `Analyzer → StructuredWorker → FilterWorker` 순서로 분석한 뒤, 원본 자산과 워커를 모두 해제하고도 살아남는 독립 복사본(`OwnedFilterResult`)을 JSON으로 출력합니다.
- [`hotswap_multitenant.zig`](hotswap_multitenant.zig): 공통 사용자 사전과 테넌트별 전용 사전을 CSV에서 바로 빌드하고, 기존 분석 요청(`ModelLease`)이 진행 중인 상태에서 한쪽 테넌트 사전만 무중단으로 새 세대로 교체하는 흐름을 보여 줍니다.

## 의존성 연결 방법

[`build.zig.zon`](build.zig.zon)에서는 현재 저장소 루트를 상대 경로(`.path = "../.."`)로 가리키고 있습니다. 별도 프로젝트에서 가져다 쓸 때는 로컬 체크아웃 경로를 지정하거나 아래처럼 Git 의존성으로 등록하면 됩니다.

```sh
zig fetch --save git+https://github.com/tiger3p/mecab-ko-zig
```

사전 바이너리는 Zig 소스 패키지에 포함되지 않으므로 실행 시점에 준비된 사전 디렉터리(`sys.dic`, `unk.dic`, `matrix.bin`, `char.bin`, `dicrc`) 경로를 넘겨주어야 합니다.

## 실행해 보기

저장소 루트에서 `zig build prepare -Doptimize=ReleaseSafe`로 기본 사전을 한 번 준비한 뒤 아래 명령으로 실행합니다.

```sh
cd examples/consumer

# 기본 분석 + 복합어 분해 + 독음/문장부호 필터 + snapshot 소유화 예제
zig build run -Doptimize=ReleaseSafe -- \
  ../../zig-out/share/mecab-ko-zig/dictionary '사과나무는 漢字를 읽었다.'

# 네이티브 CSV 빌드 + RuntimeModel 무중단 핫스왑 + 멀티테넌트 격리 예제
zig build run-hotswap -Doptimize=ReleaseSafe -- \
  ../../zig-out/share/mecab-ko-zig/dictionary
```

[`main.zig`](main.zig)는 메모리 수명 검증을 보여 주기 위해 한 번 실행할 때마다 사전 로드부터 해제까지 모두 수행합니다. 실제 서버에서는 사전과 모델(`CandidateModel` 또는 `RuntimeModel`)을 프로세스 시작 시 한 번만 띄워 두고, 스레드마다 워커를 재사용하는 구성을 권장합니다.
