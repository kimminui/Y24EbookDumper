<p align="center">
  <img src="docs/images/hero.png" alt="서가: YES24에서 읽는 책이 맥의 책장에 꽂힙니다" width="100%">
</p>

<p align="center">
  <img alt="버전 1.0.0" src="https://img.shields.io/badge/version-1.0.0-0b5c50?style=for-the-badge&labelColor=1c1c1e">
  <img alt="macOS 15 이상" src="https://img.shields.io/badge/macOS-15%2B-d9a520?style=for-the-badge&logo=apple&logoColor=white&labelColor=1c1c1e">
  <img alt="Swift 6" src="https://img.shields.io/badge/Swift-6-c8442e?style=for-the-badge&logo=swift&logoColor=white&labelColor=1c1c1e">
  <img alt="Python 3.10~3.13" src="https://img.shields.io/badge/Python-3.10~3.13-8c6bb1?style=for-the-badge&logo=python&logoColor=white&labelColor=1c1c1e">
</p>

<p align="center">
  <a href="#시작하기"><b>시작하기</b></a> ·
  <a href="#기능"><b>기능</b></a> ·
  <a href="#작동-방식"><b>작동 방식</b></a> ·
  <a href="#자주-묻는-질문"><b>자주 묻는 질문</b></a> ·
  <a href="#개발"><b>개발</b></a>
</p>

<br>

**서가**는 YES24 eBook 뷰어로 연 책을 EPUB과 PDF로 저장하고, 표지가 보이는 책장에 모아 주는 맥 앱입니다. 뷰어에서 책을 읽기만 하면 메뉴 막대에서 조용히 받아 두고, 저장이 끝나면 알려 줍니다.

- **표지로 고르는 책장.** 저장한 책이 표지와 함께 꽂히고, 새로 들어온 책에는 NEW 띠가 붙습니다.
- **앱 안에서 바로 미리보기.** 스크롤로 넘기고, 목차에서 원하는 장으로 갑니다.
- **메뉴 막대에 상주.** 창을 닫아도 계속 받고, 지금 몇 장까지 모였는지 보여 줍니다.
- **모두 내 맥 안에서.** 저장한 책과 기록은 이 맥의 폴더에만 남습니다.

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/shelf-dark.png">
  <img src="docs/images/shelf-light.png" alt="표지가 줄지어 있는 책장과, 고른 책의 미리보기와 목차" width="100%">
</picture>

<p align="center"><sub>화면 속 책은 모두 설명을 위해 만든 가상의 책입니다.</sub></p>

## 기능

<table>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/images/gather.png" alt="모으는 중인 책의 표지가 받은 만큼 색으로 채워지는 화면">
      <h3>모으는 과정이 보입니다</h3>
      받은 만큼 표지에 색이 차오르고, 아직 받지 못한 장은 목록에 <code>대기</code>로 남습니다. 빠진 곳을 확인하고 연결을 유지한 채 뷰어에서 그 장을 열면 됩니다.
    </td>
    <td width="50%" valign="top">
      <img src="docs/images/reader.png" alt="두 쪽을 나란히 펼친 크게 보기">
      <h3>크게 펼쳐 읽기</h3>
      <kbd>스페이스</kbd>를 누르면 두 쪽이 나란히 펼쳐집니다. <kbd>←</kbd> <kbd>→</kbd>나 스크롤로 넘기고 <kbd>esc</kbd>로 닫습니다.
    </td>
  </tr>
  <tr>
    <td width="50%" valign="top">
      <img src="docs/images/select.png" alt="책 세 권을 함께 고른 화면과 PDF 목차">
      <h3>여러 권을 한 번에</h3>
      <kbd>⌘</kbd>을 누른 채 표지를 눌러 여러 권을 고르고, 맥의 공유 메뉴로 내 다른 기기에 보냅니다. PDF도 목차가 있으면 함께 보여 줍니다. <kbd>⌘</kbd><kbd>⌫</kbd>이나 <kbd>⌘</kbd><kbd>D</kbd>로 휴지통에 보내고 <kbd>⌘</kbd><kbd>Z</kbd>로 되돌립니다.
    </td>
    <td width="50%" valign="top">
      <p align="center"><img src="docs/images/panel.png" alt="메뉴 막대에서 여는 작은 창: 연결 상태, 감지 스위치, 모으는 책" width="62%"></p>
      <h3>메뉴 막대에서 켜고 끄기</h3>
      EPUB과 PDF 감지를 따로 켜고 끕니다. 진행 상황을 확인하고, 책을 누르면 책장이 열립니다.
    </td>
  </tr>
</table>

이런 것도 됩니다.

- **끌어서 놓기.** 표지를 Finder, 메일, 메신저로 끌면 책 파일이 복사됩니다. 여러 권을 고른 뒤 끌면 함께 갑니다. 반대로 EPUB 파일이나 수집 폴더를 창에 끌어 놓으면 바로 열립니다.
- **정렬.** 저장한 날, 제목, 저자 순으로 책장을 늘어놓고, 순서를 뒤집을 수 있습니다. 고른 순서는 다음에 열 때도 남습니다.
- **제목이 붙은 PDF.** 뷰어의 책 정보에서 제목과 저자를 가져와 파일 이름을 책 제목으로 바꿉니다.
- **다시 만들기.** 모아 둔 데이터가 있으면 뷰어 없이도 EPUB을 다시 만듭니다.
- **EPUB을 PDF로.** 46판, A5, 신국판, B5, 46배판 가운데 그림과 코드가 가장 적게 잘리는 크기를 찾아 PDF를 만듭니다. 목차는 책갈피로 들어갑니다.
- **자동 재연결.** 뷰어가 꺼졌다 켜지면 알아서 다시 연결합니다. 이때 읽던 EPUB은 새로 모으기 시작합니다.
- **밝은 화면과 어두운 화면.** 맥의 설정을 따라갑니다.

## 시작하기

> [!IMPORTANT]
> 서가는 실행 중인 YES24 뷰어에 연결해서 동작합니다. 시스템 무결성 보호(SIP)가 켜진 맥에서는 이 연결이 막힙니다. SIP를 끄면 맥 전체의 보호가 약해지므로, 필요한 경우에만 끄고 다 쓴 뒤에는 다시 켜세요.

**준비물:** macOS 15 이상, [Python 3.10~3.13](https://www.python.org/downloads/macos/), Xcode 명령줄 도구 (`xcode-select --install`), YES24 eBook 뷰어 (`/Applications/YES24_eBook.app`)

#### 1. 내려받기

앱이 이 폴더 안의 파일을 사용하므로, 계속 둘 자리에서 받으세요.

```sh
git clone https://github.com/kimminui/Y24EbookDumper.git
cd Y24EbookDumper
```

#### 2. 설치하기

```sh
./install.sh
```

Python 환경과 앱(`mac/Seoga.app`)을 만들고 엽니다. 맥에서는 `서가`라는 이름으로 보입니다. 맥이 앱을 막으면 **시스템 설정 → 개인정보 보호 및 보안**에서 **그래도 열기**를 누르세요.

#### 3. 책 읽기

뷰어를 켜고 서가에서 **뷰어 연결**을 누른 다음, 평소처럼 책을 열어 읽습니다. 저장된 책은 `decrypted` 폴더에 들어갑니다. 다른 곳에 저장하려면 연결을 끊은 상태에서 **폴더** 메뉴의 **변경…**을 누르세요.

## 작동 방식

```mermaid
flowchart LR
    V["YES24 뷰어<br>책을 열고 읽기"] -->|"받은 조각"| C["감지 코어<br>Python · Frida"]
    C --> E["EPUB 조립<br>목차 · 표지 · 이미지"]
    C --> P["PDF 저장"]
    E --> S["서가 앱<br>Swift · SwiftUI"]
    P --> S
    S --> N["알림 · 메뉴 막대"]
    S --> B["책장 · 미리보기 · 공유"]
```

화면은 Swift로 만든 앱이, 감지와 저장은 Python 코어가 맡습니다. 둘은 별도 프로세스로 돌면서 한 줄에 하나씩 JSON을 주고받습니다. 어느 한쪽이 멈춰도 이미 받은 데이터는 남습니다.

EPUB은 뷰어가 실제로 읽은 조각만으로 만듭니다. 새 조각이 3초 동안 들어오지 않으면 저장하고, 더 들어오면 같은 파일을 갱신합니다. 책의 원본 목록을 찾으면 순서와 표지를 그대로 따르고, 찾지 못한 연결은 보고서에 남깁니다.

더 자세한 내용은 [저장 방식과 수집 데이터](docs/capture.md), [감지 코어 기록](docs/core-notes.md)에 있습니다.

## 자주 묻는 질문

<details>
<summary><b>책을 내려받았는데 일부만 저장됩니다.</b></summary>
<br>
EPUB은 뷰어가 읽어 들인 장만 받을 수 있습니다. 책 정보에서 <code>대기</code>로 표시된 장을 뷰어에서 열면 같은 파일에 더해집니다. 단, 연결이 이어져 있는 동안에만 그렇습니다. 연결을 끊었다가 다시 읽으면 새로 읽은 장만 담긴 <code>제목 (2).epub</code>이 따로 생기므로, 한 권은 한 번 연결한 동안 끝까지 읽는 것이 좋습니다. 본문, 이미지, 스타일이 빠진 채 저장된 책은 책장에 날짜 대신 <code>이미지 60개 빠짐</code>처럼 표시되고, 표지도 받은 만큼만 색이 찹니다. 책 정보에서 <b>빠진 것만</b>을 켜면 어느 장에서 빠졌는지, 이미지는 그 장의 어디쯤인지 볼 수 있습니다.
</details>

<details>
<summary><b>“YES24_eBook 프로세스를 찾을 수 없습니다”라고 나옵니다.</b></summary>
<br>
YES24 뷰어를 먼저 켠 다음 다시 연결하세요. 뷰어가 켜져 있는데도 연결되지 않으면 위의 SIP 안내를 확인하세요.
</details>

<details>
<summary><b>한 번에 여러 권을 읽어도 되나요?</b></summary>
<br>
EPUB은 한 번 연결한 동안 한 권만 받습니다. 저장을 마치면 나타나는 <b>새로 시작</b>을 누른 뒤 다음 책을 여세요. 다 받지 않은 책에서 넘어갈 때는 <b>연결 끊기</b>를 누르고 다시 연결하면 됩니다. 서로 다른 책이 섞이는 것을 막기 위한 제한입니다.
</details>

<details>
<summary><b>폴더를 옮겼더니 앱이 연결되지 않습니다.</b></summary>
<br>
앱에는 설치할 때의 폴더 위치가 적혀 있습니다. 옮긴 폴더에서 <code>bash install.sh</code>를 다시 실행하세요. 저장 폴더를 바꾼 적이 있다면 앱의 <b>폴더</b> 메뉴에서 위치도 확인하세요.
</details>

<details>
<summary><b>알림이 오지 않습니다.</b></summary>
<br>
맥 설정에서 서가의 알림이 꺼져 있으면 앱에 안내가 나타납니다. <b>켜기…</b>를 누르면 해당 설정이 열립니다.
</details>

## 개발

```sh
.venv-1/bin/python -m unittest discover -s tests   # 감지 코어 테스트 70개
mac/build.sh test                                  # 앱 테스트 42개
mac/build.sh                                       # mac/Seoga.app 만들기
mac/package.sh                                     # 앱까지 담은 zip 만들기
```

```text
mac/          서가 앱(Swift), Python 코어와 잇는 bridge.py
core/         연결, 감지 세션, 책 구조 분석
extractors/   받은 메시지 처리
hooks/        뷰어에서 실행되는 스크립트
utils/        EPUB 조립, PDF 저장, 이름 관리
tests/        감지 코어 테스트
docs/         저장 방식과 설계 기록
```

`decrypted/`와 `captures/`에는 저장한 책과 수집 데이터가 들어 있습니다. Git에서 제외되어 있으니 그대로 두세요.

## 지켜 주세요

직접 구매한 책을 개인적으로 보관하는 용도로만 사용하세요. 저장한 파일을 다른 사람에게 나누거나 올리면 저작권법에 어긋날 수 있습니다. 이 프로젝트는 예스이십사와 관련이 없습니다.

<br>

<p align="center">
  <img src="docs/images/icon.png" alt="" width="72"><br>
  <sub>서가 1.0.0</sub>
</p>
