# 원본 출처와 라이선스 고지

`mecab-ko-zig`는 아래 공식 은전한닢 배포본의 사전 체계와 동작을 기준으로 구현되었습니다. 원본 압축 파일과 컴파일된 사전 바이너리는 이 Git 저장소에 커밋하지 않으며, 고정 다운로드 URL과 SHA-256 해시는 [`sources.lock.json`](sources.lock.json)에 기록해 두었습니다.

## MeCab-ko 엔진

- 원본: <https://bitbucket.org/eunjeon/mecab-ko> (`mecab-0.996-ko-0.9.2`)
- 원 저작권:
  - Copyright (c) 2001-2008, Taku Kudo
  - Copyright (c) 2004-2008, Nippon Telegraph and Telephone Corporation

원본 동봉 [`COPYING`](third_party/licenses/mecab-ko/COPYING)은 GPL, LGPL, BSD 3-Clause 세 가지 라이선스 중 하나를 선택해 이용할 수 있도록 허용하고 있습니다. 이 프로젝트는 그중 **BSD-3-Clause** 조건을 선택해 이식 코드와 바이너리 배포에 필요한 원 저작권·면책 고지를 유지하며, 원본 라이선스 전문인 [`COPYING`](third_party/licenses/mecab-ko/COPYING), [`BSD`](third_party/licenses/mecab-ko/BSD), [`GPL`](third_party/licenses/mecab-ko/GPL), [`LGPL`](third_party/licenses/mecab-ko/LGPL)을 수정 없이 함께 보관합니다.

## mecab-ko-dic 사전

- 원본: <https://bitbucket.org/eunjeon/mecab-ko-dic> (`mecab-ko-dic-2.1.1-20180720`)
- 라이선스: **Apache License 2.0** ([`COPYING`](third_party/licenses/mecab-ko-dic/COPYING), [`AUTHORS`](third_party/licenses/mecab-ko-dic/AUTHORS))

사전의 라이선스는 엔진의 BSD-3-Clause와 별개입니다. `zig build prepare -Dbundle=...` 등으로 컴파일된 사전을 함께 묶어 배포할 때는 반드시 원본 `mecab-ko-dic`의 저작권 고지와 Apache-2.0 라이선스 사본을 동봉해야 합니다(번들 생성 시 자동으로 포함됩니다).
