<p align="center">
  <img src="../images/icon.png" width="96" height="96" alt="">
</p>
<h1 align="center">MochiMount</h1>
<p align="center"><strong>Finder에서 바로 쓰는 123Pan.</strong></p>
<p align="center">
  <a href="https://github.com/Wiiokk/MochiMount/releases/tag/v1.0">v1.0 다운로드</a> ·
  <a href="../v1.0.md">릴리스 노트</a> ·
  <a href="../../CHANGELOG.md">버전 기록</a> ·
  <a href="../../LICENSE">MIT</a>
</p>

[English](../../README.md) · [简体中文](README.zh-Hans.md) · [繁體中文](README.zh-Hant.md) · [日本語](README.ja.md) · **한국어** · [Deutsch](README.de.md) · [Français](README.fr.md) · [Español](README.es.md) · [Português (Brasil)](README.pt-BR.md)

클라우드 파일을 평소 쓰던 Mac 앱으로 열고, 외출하기 전에는 프로젝트를 통째로 Mac에 보관하세요. 중요한 파일은 업로드한 다음 123Pan에서 다시 읽어 원본과 내용이 같은지 확인할 수 있습니다.

MochiMount는 WebDAV와 Apple의 File Provider를 사용해 Finder 사이드바에 **123云盘** 위치를 하나 추가합니다. 파일은 필요할 때 내려받고, 전송 상태는 메뉴 막대에서 확인할 수 있습니다. **macOS 14 이상을 실행하는 Apple Silicon Mac**에서 기본으로 동작합니다. Rosetta, 커널 드라이버 또는 별도의 시스템 데몬이 필요하지 않습니다.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="../images/v1/ko-dark.png">
  <img src="../images/v1/ko-light.png" width="960" alt="동영상 업로드 진행률, 완료된 다운로드 두 건, 로컬 저장 공간 사용량을 보여 주는 MochiMount 예시 화면">
</picture>

## 작은 폴더로 시작하기

1. [v1.0 릴리스 페이지](https://github.com/Wiiokk/MochiMount/releases/tag/v1.0)에서 `MochiMount-v1.0-arm64.zip`과 `SHA256SUMS.txt`를 같은 폴더에 다운로드합니다. 터미널에서 해당 폴더로 이동한 다음 아래 명령을 실행합니다. 결과에 `OK`가 표시되는지 확인합니다.

   ```sh
   shasum -a 256 -c SHA256SUMS.txt
   ```

2. 압축을 풀고 앱을 `/Applications` 또는 `~/Applications`로 옮긴 후 실행합니다. **이 빌드는 로컬 서명을 사용하며 Apple 공증을 받지 않았습니다.** macOS가 실행을 차단할 수 있습니다. 출처를 확인할 수 없다면 보안 설정은 그대로 두고 소스 코드를 검토한 후 직접 빌드하세요.
3. ‘연결 관리’에서 ‘앱 암호 받기’를 선택합니다. [123Pan WebDAV 설정](https://www.123pan.com/thirdPartyMount/?source_page=tool)에서 테스트 폴더에 필요한 권한만 부여한 다음, 화면에 표시된 계정과 **앱 암호**를 입력합니다. 기본 주소는 `https://webdav.123pan.cn/webdav`이며 앱 암호는 로그인 키체인에 저장됩니다.
4. ‘테스트 및 저장’을 누르고 ‘내 드라이브’에서 ‘Finder 위치 활성화’를 선택합니다. 메시지가 나타나면 Finder에서 확장 프로그램을 활성화합니다. 사이드바의 **123云盘**에 작은 파일을 복사해 보세요. 업로드하려면 쓰기 권한이 필요합니다.

업데이트할 때는 앱과 Finder의 전송이 모두 끝날 때까지 기다리세요. 기존 앱을 종료하고 같은 위치에 새 버전을 설치합니다. Finder 위치와 키체인은 유지합니다. 다시 인증하라는 메시지가 나타나면 계정과 권한을 부여한 폴더가 모두 일치할 때만 ‘기존 폴더 유지’를 선택하세요. 확실하지 않다면 취소하세요.

## Finder 사용법

| 작업 | 방법 |
| --- | --- |
| 오프라인으로 작업하기 | Control 키를 누른 채 파일을 클릭한 다음 ‘다운로드 유지’ 또는 ‘날짜를 지정해 유지…’를 선택합니다. 다운로드가 끝난 후 연결을 끊으세요. ‘다운로드 유지 해제’를 선택하면 일반 캐시 정책이 다시 적용됩니다. |
| 저장 공간 확보하기 | ‘Finder 로컬 복사본 제거’ 또는 Finder의 ‘다운로드 제거’를 사용합니다. ‘로컬 저장 공간’에서 최근 업로드를 볼 수 있습니다. 기본적으로 24시간 동안 사용하지 않은 임시 다운로드의 정리를 요청하고, macOS가 실제 정리 시점을 결정합니다. |
| 프로젝트 확인하기 | ‘전송’ → ‘일괄 업로드’에서 진행 상황을 확인합니다. 업로드할 때 ‘로컬 SHA-256 저장’으로 원본 목록과 해시를 보관한 후 ‘일괄 대조’를 실행하세요. |
| 실수로 인한 변경 방지 | 처음에는 ‘읽기 전용 모드’를 사용해 보세요. 쓰기 권한이 있는 폴더에는 ‘삭제 보호 켜기(7일)’ 기능을 적용할 수 있습니다. ‘최근 삭제된 항목’의 보호 항목은 클라우드 공간을 차지합니다. |
| 로그인 시 조용히 시작하기 | ‘설정’에서 ‘로그인 시 MochiMount 실행’과 ‘로그인 시 메인 윈도우 가리기’를 켭니다. ‘MochiMount 실행 시 Finder 위치 켜기’ 옵션은 별도로 설정합니다. |

**파일을 삭제하면 클라우드와 다른 기기에서도 사라질 수 있습니다.** Mac의 저장 공간만 확보하려면 다운로드를 제거하세요. 다른 볼륨으로 드래그하면 복사본이 생기고 원래 위치에서 동기화가 계속될 수 있습니다. 중요한 파일은 따로 백업하세요.

## 업로드가 잘 되었나요?

- **대기열이 비어 있으면** 확인 시점에 알려진 대기 작업이 없다는 의미입니다. Finder 대기열에는 양방향 변경 사항이 모두 포함될 수 있습니다.
- ‘업로드 시 크기 일치’는 업로드 당시 서버가 반환한 바이트 수가 예상과 일치했다는 뜻입니다. ‘클라우드 다시 대조’로 메타데이터를 새로 고칠 수 있습니다.
- ‘클라우드 복사본 검증’은 파일 전체를 다시 다운로드합니다. 원본의 SHA-256 값과 일치할 경우 ‘내용 검증됨’이 표시됩니다. 원본 해시가 없으면 반환된 해시를 원본과 직접 비교하세요. 1 GB 파일을 확인하면 약 1 GB를 추가로 다운로드합니다.

연결이 끊어져도 원본 파일을 보관하세요. 서버에서 버전과 범위를 확인할 수 있는 경우 앱 내 다운로드는 중단된 위치에서 재개됩니다. 업로드를 재시도하면 파일 전체가 다시 전송됩니다. Finder는 자체적으로 전송을 관리합니다. 재시도하기 전에 대상 폴더부터 확인하세요.

## 1.0의 변경 사항

**빌드 41**의 ‘동기화 문제’ 화면은 Finder의 현재 작업, 확인이 필요한 항목, 과거 기록을 구분합니다. 확인이 불완전하면 상태를 미확정으로 두고 나중에 다시 확인합니다. 기존 폴더 연결은 식별 정보가 일치할 때만 복구합니다. 원본과 대상을 확인한 후 ‘지우기’를 선택하면 해당 문제와 일치하는 이전 재시도 기록이 보관됩니다. 거부된 쓰기 작업은 성공한 업로드로 처리되지 않습니다.

앱, 메뉴 막대, Finder 동작과 알림은 macOS의 선호 언어를 따릅니다. 위의 9가지 언어 옵션에는 중국어 간체와 번체가 모두 포함됩니다. 지원 언어와 일치하지 않으면 영어가 사용됩니다. Finder 위치 이름은 항상 **123云盘**입니다.

## 소스에서 빌드하기

Apple Silicon Mac에 최신 Swift 도구 모음, macOS SDK와 Python 3을 준비하세요.

```sh
git clone https://github.com/Wiiokk/MochiMount.git
cd MochiMount
git switch --detach v1.0
bash Scripts/test.sh
bash Scripts/test-localizations.sh
bash Scripts/build-app.sh
```

빌드된 앱은 `dist/v1.0/MochiMount.app`에 있습니다. Finder 연동을 확인할 때는 앱 번들을 실행하세요. Swift 실행 파일만으로는 내장 확장 프로그램과 언어 리소스를 사용할 수 없습니다.

MochiMount는 독립적인 오픈 소스 프로젝트입니다. 123Pan의 WebDAV 접근 권한이 필요하며 서비스 제공 여부와 권한은 123Pan이 관리합니다. MIT 라이선스는 저작권 및 허가 고지를 유지하는 조건으로 수정과 상업적 사용을 허용합니다.

[개발 참여](../../CONTRIBUTING.md) · [보안 문제 신고](../../SECURITY.md) · [MIT 라이선스](../../LICENSE)
