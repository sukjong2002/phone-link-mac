# PhoneLinkMac 구현 및 검증 기록

Android(**Link to Windows**)용 macOS SwiftUI 앱과 Swift 6 프로토콜 패키지입니다. 앱 실행에는 Node나 Windows가 필요하지 않습니다.

## Xcode에서 실행

`PhoneLinkMac.xcodeproj`를 열고 **PhoneLinkMac App** 스킴에서 **My Mac**을 선택한 뒤 Run(⌘R)을 누릅니다. **Signing & Capabilities**에서 본인 Apple 계정의 팀(Personal Team 포함)을 선택하거나, 저장소 루트에 gitignore된 `Local.xcconfig`를 만들어 `DEVELOPMENT_TEAM = <팀 ID>`를 지정합니다(`Config.xcconfig` 참고).

Xcode 앱은 Apple Development 인증서와 프로비저닝 프로파일로 서명되며, 등록을 macOS 데이터 보호 키체인에 이 Mac에서만 사용할 수 있는 항목으로 저장합니다. 처음 실행했을 때 새 키체인에 등록이 없으면 기존 로그인 키체인의 등록을 복사합니다. macOS가 기존 항목 접근을 묻는 경우 한 번 허용하면 됩니다. 이전에 성공한 Microsoft 로그인과 휴대폰 QR 승인은 이 등록으로 재사용합니다. 새 항목이 생기면 다음 실행부터는 그 항목을 사용합니다. 연결 해제 시에는 서버에서 해제를 확인한 뒤 두 저장소의 항목을 지웁니다.

## 휴대폰 연결과 파일 받기

앱에는 휴대폰이 한 대로 표시되지만, 내부적으로는 같은 Microsoft 계정에 Phone Link(PL)와 Windows CrossDevice(WEA)를 함께 등록합니다. 처음 연결할 때 Microsoft 로그인 1회와 휴대폰 QR 승인 1회로 얻은 인증 토큰과 `pop-device-key`를 이어받아 PL 등록 직후 WEA까지 자동으로 등록합니다. 자동 WEA 등록이 실패하거나 기존 연결에 파일 받기만 추가할 때는 기존 연결을 해제할 필요 없이 **파일** 탭의 **휴대폰에서 파일 받기 설정**으로 별도 진행할 수 있습니다.

Mac에서 휴대폰으로 보내는 파일은 기존 PL 연결을 사용합니다. 휴대폰에서 파일을 받는 WEA 연결은 PL 연결 뒤 별도로 Nano 직접 연결을 시도합니다. **2026-11-23 16:40 실기기 확인.** 앱의 **휴대폰에서 파일 받기 설정**으로 WEA를 등록하면 S25+ 공유 목록에 `PhoneLinkMac`이 나타납니다. 이 Mac을 선택해 보낸 836,660바이트 JPEG 한 장이 `/fileshare_android2cdeh_phase1` 요청을 거쳐 다운로드 폴더에 저장됐습니다. 같은 날 앞선 시험에서는 Node 시험 클라이언트로 만든 WEA 등록이 공유 목록에 나타나지 않았습니다. 그 시험은 기기 목록 화면과 공유 목록이 갱신되기 전에 끝냈을 수 있으며, 원인은 가리지 못했습니다.

## Android의 PC 배터리와 상단 공유 문제 해결

2026-12-07에 S25+의 PC 배터리·네트워크 표시와 사진 공유창 상단의 MacBook 바로가기를 복구했습니다. 배터리 85%와 Wi-Fi 표시는 실기기 화면에서 확인했고, 상단 MacBook 표시는 사용자가 최종 확인했습니다.

### PC 배터리와 네트워크가 알 수 없음으로 표시될 때

#### 원인

Mac은 WEA `/remotedevicestatus` 요청에 배터리 85%와 Wi-Fi 정보를 반환했고 전송 확인도 받았습니다. Android 클라이언트는 이 응답을 받은 뒤 이어지는 WEA `/clipboard` 기능 상태 조회가 완료되어야 배터리·네트워크 화면 상태를 적용합니다. 기존 `Phone.answerDeviceRequest`는 WEA의 클립보드 조회에 `nil`을 반환해 이 후속 처리가 대기했습니다.

#### 해결과 확인

- `Sources/PLFeatures/Phone.swift`에서 WEA 요청도 기존 `answerClipboard` 처리기로 전달합니다. WEA 세션은 클립보드 기능 상태 `9`(`FEATURE_OFF`)와 요청의 상관 ID를 반환합니다.
- `Tests/PhoneLinkKitTests/WireTests.swift`의 `testCrossDeviceRole`에서 실제 DRM 진입점으로 WEA 상태 조회를 보내 응답 상태와 상관 ID를 검사합니다. 기존 코드에서 실패하던 시험이 수정 뒤 통과했습니다.
- 수정 앱을 실행하고 휴대폰의 **Windows와 연결** 홈을 새로고침합니다. 이번 검증에서는 **85%**와 **Wi-Fi, 신호 강함**이 표시됐습니다.
- 진단 로그에서 `Mac status reply`, `Mac status response acknowledged`, `Phone requested clipboard feature status`를 함께 확인합니다. 배터리 응답 전송 확인 뒤의 클립보드 상태 조회까지 추적해야 화면 갱신 경로를 확인할 수 있습니다.

### 사진 공유창 상단에서 MacBook이 사라졌을 때

#### 원인

서버에서 직접 조회한 현재 PL·WEA 등록 모두 공유용 `distinguishedDeviceId`가 비어 있었습니다. Android 클라이언트는 공유 대상의 장치 식별자가 비어 있으면 상단 공유 바로가기 등록에서 제외합니다. 저장된 장치 인증 토큰도 만료돼 있었습니다. 이번 조사에서는 식별자를 없앤 최초 서버 요청까지 특정하지 못했습니다.

이전 조사에서는 장치에 결합되지 않은 일반 OAuth 토큰으로 `SetDeviceInfo`를 호출하면 공유용 Windows 식별자가 지워지는 동작을 확인했습니다. 현재 `EnrollmentClient.updateDeviceInfo`는 저장된 장치 인증을 재사용하며, 그 인증이 만료되면 메타데이터 갱신을 보류합니다. 공유용 인증은 개별 등록에 저장되므로 새로 만든 PL·WEA 등록에도 장치 인증 적용 여부를 확인해야 합니다.

#### 해결 절차

1. `--diagnose-direct-share`로 앱을 실행해 서버 등록을 조회합니다. `Direct Share registration` 로그의 `distinguishedDeviceId present=false`가 이번 장애에서 관측한 상태입니다.
2. 같은 Mac의 장치 증명과 Microsoft 사용자 로그인 승인으로 새 장치 결합 DCG SAPI 토큰을 발급합니다. 이번 복구에는 로컬 `.build/direct-share-research` 진단 도구와 휴대폰의 Microsoft 로그인 승인을 사용했습니다.
3. 실행 중인 앱을 종료한 뒤 프로젝트 루트에서 새 토큰 파일을 가져옵니다.

   ```sh
   open build/Debug/PhoneLinkMac.app --args \
     --authorize-direct-share /path/to/device-bound-token.json \
     --diagnose-direct-share
   ```

   토큰 JSON에는 `access_token`, `audience`, ISO 8601 형식의 `expires_at`이 있어야 합니다. `audience`의 `scope` 값은 `service::msatoken.dcg.microsoft.com::SAPI`이며, 가져올 때 만료까지 60초보다 많이 남아 있어야 합니다. 앱은 활성 PL·WEA 등록 각각에 `authorizeDirectShare`를 적용하고 서버 식별자 발급을 확인합니다.
4. `Direct Share device-bound authorization saved for PL`과 `Direct Share device-bound authorization saved for WEA`를 확인합니다. 서버 조회에서 `distinguishedDeviceId present=true`인지 확인하고, 일반 앱 재실행 뒤에도 유지되는지 검사합니다.
5. 휴대폰의 **Windows와 연결** 홈을 새로고침하고 사진 공유창을 다시 엽니다. 이번 복구에서는 Android 동적 공유 대상이 3개에서 4개로 늘었고, 사용자가 상단 MacBook 표시를 확인했습니다.

#### 현재 제약

장치 결합 토큰의 발급·갱신은 로컬 진단 도구와 사용자 로그인 승인으로 수행했습니다. 앱에는 토큰 가져오기와 등록별 저장·재사용, 만료 시 메타데이터 갱신 보류가 구현돼 있습니다. 장치 인증 토큰의 자동 갱신은 추가 구현이 필요합니다.

두 문제의 수정 검증에서 `swift run PhoneLinkKitTests --nano-loopback` 46개 시험과 Xcode Debug 빌드·서명 검증이 통과했습니다.

## SwiftPM 로컬 빌드와 시험

```sh
./Build-LocalApp.sh
open .build/PhoneLinkMac.app
./Build-DMG.sh
swift run PhoneLinkKitTests
# 선택(메인테이너 전용): 이웃 ../phone-link-offline 모의 피어가 있을 때
swift run PhoneLinkKitTests --nano-loopback
```

로컬 빌드 스크립트(`Build-LocalApp.sh`)와 배포 이미지 스크립트(`Build-DMG.sh`)는 SwiftPM 실행 파일과 PNG 기반 `Resources/AppIcon.icns`를 빈 스테이징 폴더에서 앱 번들로 조립하고 서명을 검증합니다. 이 빌드들은 `PhoneLinkMac.entitlements` 없이 기존 로그인 키체인 경로를 사용하므로, 기존 Xcode 빌드(데이터 보호 키체인)에서 DMG 빌드로 전환할 때는 재페어링이 필요할 수 있습니다. `Build-DMG.sh`는 Universal(`arm64` + `x86_64`) Release 바이너리로 `.build/dist/PhoneLinkMac-<버전>-universal.dmg`와 `.sha256`을 만들고 `hdiutil verify` 및 읽기 전용 마운트 검증까지 수행하며, `--release`로 Draft GitHub Release 업로드를 지원합니다.

앱은 저장된 등록을 실행 중 한 번 읽고, 재연결에는 메모리의 등록을 사용합니다. Microsoft가 새 갱신 토큰을 발급하면 키체인에 저장합니다. 키체인 접근에 실패하면 자동 재시도를 멈추고 앱에서 다시 확인할 수 있습니다.

ad-hoc 서명은 바이너리가 바뀔 때 macOS가 새 앱으로 판단할 수 있습니다. 현재 빌드에 대한 키체인 접근 창에서 **항상 허용**을 선택하면 같은 빌드를 다시 열 때 승인 요청을 줄일 수 있습니다. 빌드 결과가 동일하면 `Build-LocalApp.sh`는 서명된 번들을 재사용합니다. 고정 자체 서명 코드서명 인증서나 Apple Development / Developer ID 서명 신원이 설치돼 있으면 `PHONELINK_SIGNING_IDENTITY`에 인증서 이름이나 SHA-1 식별자를 지정해 빌드마다 같은 신원을 사용할 수 있습니다.

## 구현 및 검증 상태

| 기능 | Swift 구현 | 모의 시험 통과 | S25+ 확인 | 기기·등록 제한 |
| --- | --- | --- | --- | --- |
| 인증·키체인 | 기기 코드·QR, 등록 갱신, 서버 해제 확인, 데이터 보호 키체인 저장 구현 | 로그인 키체인 저장·조회·회전·삭제 확인 | Xcode 서명 빌드에서 기존 `PL` 등록 이전 후 재실행 시 키체인 암호·로그인·QR 없이 재접속 확인 | 기존 로그인 키체인 항목을 처음 한 번 데이터 보호 키체인으로 복사할 때만 접근 승인 필요 |
| 연결·Nano·릴레이 | DCG 토큰 캐시(`epochExpirationTime` 10분 전까지 재사용), 24시간 `DeviceCache`·오류 시 캐시 폴백, `SetDeviceInfo` 조건부 동기화, `ChannelValidation` `ProtoTraceContext` 포함, `ContextSource` `IpSrtp`·UDP 프로브·SRTP·URCP·Mux·DCG·RelayHub 대체 구현 | `--nano-loopback` 프로브·채널 검증·DCG ACK 유실·변조·중복·대용량·재접속, 24시간 `DeviceCache` 적중·429 폴백 시험 통과 | 2026-11-13 공식 헤더(`1.26101.115.0`)·`ProtoTraceContext` 적용 후 S25+에서 `Nano IpSrtp` 및 `Nano /devicestatus direct response confirmed` 통과, 15분 이상 유지 및 RelayHub 복귀 확인 | `GetDeviceInfoList`가 캐시 없이 일시 429·503을 받아도 앱 연결은 계속 진행되며 Nano와 `SetDeviceInfo`는 별도로 시도 |
| 문자 | 암호화 캐시, `/connect/v1` 커서·`capabilities.messaging` 기반 RCS 협상·참가자 테이블 빈 경우 커서 초기화, `/chat/v1` 전체 동기화(`RequestAllMessages`)·개별 첨부 파트 조회(`requestedItems=1`), MMS·RCS 첨부 바이트 슬라이싱 구현 | 배열 불일치, 다중 배치, 중단 후 커서 재개, 중복 방지, 발송 확인 순서, RCS·MMS 첨부 바이트 슬라이싱 시험 통과 | S25+에서 `rcsReceive: true` 협상 및 `/chat/v1` 전체 동기화로 대화 958개·메시지 249건·커서 7종(`sms`, `mms`, `conversation`, `subscription`, `rcs_chat`, `rcs_filetransfer`, `rcs_conversation`) 저장, 재실행 시 7종 커서 일치 확인 | 개별 `/chat/v1` 첨부 조회·저장은 모의 시험까지 확인했으며 실기기 단건 첨부 다운로드 UI 클릭은 미실행 |
| 사진·파일 | `/media/v1` 스냅샷(`MediaInfoSnapshotSize=2000`)·25건 단위 썸네일 수화·암호화 `PhotoStore` 캐시·RelayHub 원본 사진 다운로드, `NamedStreams`·`Blob` 파일 탐색·체크섬 썸네일·원본 다운로드 구현 | 목록 재시작, 체크섬 전달, `/media/v1` 원본 슬라이싱, 다운로드 SHA-256 일치, 기존 파일 보존 확인 | S25+에서 `/media/v1` 사진 메타데이터 및 25건 썸네일 배치 연속 수신(`Photos` 캐시 25 MB 저장), 파일 목록·폴더 탐색, Nano 원본 다운로드 SHA-256 일치 확인 | 일반 파일 목록 원본 다운로드는 Nano 직접 연결 필요, `/media/v1` 사진 원본 다운로드는 RelayHub에서도 동작하도록 구현(모의 시험 통과, 실기기 원본 버튼 클릭은 미실행) |
| 파일 공유 | `FileTransferToPhone`, `Manifest`·`Blob` 양방향 공유, 완료 확인 후 성공 표시 구현 | 모의 피어 양방향 바이트 일치, 완료 응답 누락 시 안내 분기 확인 | 기존 `PL` 등록으로 Mac→S25+ 전송 시 `Download/Received from PC/PhoneLinkMac` 60바이트 SHA-256 `c023df3a8fbb5ddbe80f8b579f7b4a8fe4ce9ecde1715f5ccb1d73ad4681bee1` 일치 확인 | S25+→Mac은 WEA 및 Nano 직접 연결 사용. 2026-11-23 앱 WEA 등록으로 공유 목록 표시와 JPEG 1장 수신 확인 |
| 알림·기기 상태 | 초기 스냅샷 비게시, 액션 인덱스 인라인 답장, Mac 닫기→휴대폰 삭제, 양방향 텍스트·이미지 클립보드(휴대폰→Mac `TEXT_PLAIN`·`TEXT_HTML`·`IMAGE` 항목 수신, HTML만 오면 일반 텍스트 생성, 이미지는 PNG와 원본 JPEG·HEIC로 Mac 클립보드에 반영), 벨 울리기·끄기, `/remotedevicestatus` 응답 구현 | 초기 스냅샷, 답장·삭제 연산, 클립보드 게시 수명·조회·역순·재시도, 일반 텍스트·HTML·HTML 단독·이미지·이미지+텍스트·크기 초과 응답 해석 시험 통과 | 알림 실시간 수신, 앱 및 macOS 알림 센터 GUI 답장·닫기 S25+ 반영, **벨 울리기**·**벨 끄기** 각 응답 `1`, Mac→S25+ 클립보드 게시 ACK·DRM `/clipboard` 요청 확인, 2026-11-18 S25+→Mac 클립보드(Nano, `TEXT_HTML` 단독 항목) 수신 및 Mac 클립보드 HTML·일반 텍스트 반영 확인, 같은 날 S25+→Mac 이미지 클립보드(JPEG 750 KB) 수신 및 Mac 클립보드 PNG·JPEG 반영 확인, Mac→S25+ 이미지 클립보드(Finder JPEG 3.1 MB → 978 KB로 축소, Nano 9.8초) 휴대폰 붙여넣기 확인 | 클립보드 항목은 일반 텍스트 32 KB, HTML 256 KB, 이미지 12 MB 초과 시 버림. Mac→휴대폰 이미지는 클립보드의 첫 형식이 이미지이거나 Finder에서 이미지 파일을 복사한 경우에만 게시(1 MiB 이하 PNG·JPEG는 원본 그대로, 그 밖에는 EXIF 방향을 적용해 투명 이미지는 1 MiB 이하 PNG, 나머지는 JPEG(품질 0.9)로 1 MiB 이하가 될 때까지 축소). 실제 Mac 재부팅 후 재연결은 재부팅 시점에 확인 |

### 세부 검증 기록

- **Android의 PC 배터리·네트워크 표시 (2026-12-07).** Mac은 배터리 85%·Wi-Fi 응답을 보내고 전송 확인도 받았지만, Android 홈은 이어서 WEA `/clipboard`의 기능 상태 조회가 끝나기를 기다린 뒤 화면 상태를 반영했습니다. WEA 처리기가 이 조회에 응답하지 않던 경로를 기존 클립보드 응답 처리기로 연결했습니다. WEA는 상태 `9`(기능 꺼짐)와 요청의 상관 ID를 반환합니다. 기존 코드에서 WEA 요청 시험이 실패하고 수정 뒤 Nano를 포함한 46개 시험 및 Xcode 빌드·서명 검증이 통과했습니다. 23:08 KST에 S25+ 홈의 **85%**와 **Wi-Fi, 신호 강함** 표시를 확인했습니다.
- **Android 상단 공유 등록 재인증 (2026-12-07).** 현재 MacBook의 PL·WEA 등록에 공유용 `distinguishedDeviceId`가 없던 상태를 서버 조회로 확인했습니다. Microsoft 추가 로그인 승인 뒤 새 장치 인증 토큰을 기존 두 등록에 적용했습니다. 23:01 KST에 두 프로필의 인증 저장을 확인했고, 일반 앱 재실행 후 23:03 KST에도 WEA 서버 식별자가 유지됐습니다. Android의 동적 공유 대상 수는 3개에서 4개로 늘었고, 사용자가 사진 공유창 상단의 MacBook 표시를 최종 확인했습니다. 장치 인증 토큰 갱신은 진단 도구와 사용자 로그인 승인으로 수행했습니다.
- **파일 수신 완료 상태 (2026-12-07).** `FileTransferToPcCompleted`의 각 파일에 `file_status=3`(`COMPLETED`)을 보냅니다. 기존 값 `1`(`NOT_STARTED`)을 보내면 휴대폰이 수신 완료 응답을 피어 전송 오류로 처리할 수 있었습니다. 모의 휴대폰이 완료 응답의 전송 ID·파일 ID·수신 개수·파일 상태를 검사하도록 보강했습니다. 기존 상태 값으로 시험이 실패하고 수정 후 Nano 양방향 전송을 포함한 46개 시험 및 Xcode 빌드가 통과했습니다. 18:39 KST에 S25+에서 7,762,270바이트 JPEG를 다시 보내 휴대폰의 **전송됨** 표시와 Mac 저장을 확인했습니다. 원본과 저장본의 SHA-256은 `87b085b83d050f1e32e42ebb33a2146883aad73b94585146c76fb29947d42e7c`로 일치했습니다.
- **불완전 파일 재수신 (2026-12-07).** 실기기 재시험 중 종료 신호 시점의 수신량이 7,762,270바이트 중 6,945,786바이트인 실패를 확인했습니다. Blob 종료 응답 뒤 파일 범위 검증이 실패하면 같은 NamedStreams 채널에서 해당 파일을 최대 세 번 요청합니다. 각 실패 시 임시 파일을 정리하며 전체 바이트를 받은 뒤 최종 파일을 게시합니다. 모의 피어에서 첫 요청의 1,024바이트 조각을 누락시킨 뒤 두 번째 요청으로 복구하고 완료 상태 `3`을 보내는 경로, 계속 누락될 때 재시도를 종료하고 임시 파일을 지우는 경로를 확인했습니다. 누락을 강제로 발생시킨 복구 경로의 검증은 모의 피어 기준입니다.
- **429와 재연결 범위.** 토큰을 넣지 않은 기기 목록 조회에서도 Microsoft 게이트웨이의 HTTP 429(`Concurrency limit exceeded.`)를 관측했습니다. 제한이 적용되는 단위는 확인되지 않았습니다. Android 클라이언트는 이 기기 목록 조회로 신뢰 피어 목록을 동기화합니다. 같은 등록에서 S25+가 `ChannelValidation`에 `availability=4`, `version=7`을 반환했습니다.
- **RelayHub 및 Nano 재연결 동작.** 휴대폰 탭의 **재연결할 때 Nano 직접 연결 시도**는 기본적으로 켜져 있습니다. 이 옵션을 끄면 PL 연결이 저장된 기기 정보가 있을 때 Microsoft 기기 목록 조회를 건너뛰고 Nano도 협상하지 않습니다. 별도로 설정한 WEA 파일 받기 연결은 이 옵션과 관계없이 Nano를 시도합니다. 저장된 등록으로 DCG 인증 및 RelayHub 협상은 계속 수행합니다. 사진·파일 목록과 썸네일은 RelayHub에서 열립니다. 원본과 파일 공유 전송은 Nano에 의존합니다. 휴대폰에서 보낸 클립보드 게시는 휴대폰의 클라우드 신뢰 목록이 채워져 있어야 Mac에 도착합니다. 옵션을 끈 상태에서 Nano를 다시 검증할 때는 설정을 켠 뒤 파일 또는 사진 탭의 **Nano 다시 연결**을 사용합니다.
- **2026-11-13 프로토콜 정렬 및 재검증.** 공식 앱(`1.26101.115.0`) 기준 `DCG-*`·`AuthorizationPortal: FirstPartyAppsRepo`·`x-bt-content` 헤더, `DCG` 토큰 재사용, `GetDeviceInfoList` 24시간 `DeviceCache`와 429 폴백, `ChannelValidation` `ProtoTraceContext`를 적용했습니다. S25+ 실기기에서 `Nano IpSrtp`와 `Nano /devicestatus direct response confirmed`, `Messaging connect accepted (rcsReceive: true)`·`/chat/v1` 전체 동기화(대화 958개·메시지 249건·커서 7종 저장 및 재실행 일치), `/media/v1` `MediaInfoSnapshotSize=2000` 기반 대용량 썸네일 배치 수신(`Photos` 암호화 캐시 25 MB)을 확인했습니다. `swift run PhoneLinkKitTests --nano-loopback` 30개와 `xcodebuild` 서명 빌드를 통과했습니다.
- **네트워크 상태.** 휴대폰이 보고한 네트워크 유형은 메뉴 막대와 휴대폰 탭에 표시합니다. 휴대폰 탭에는 데이터 사용량 기준 연결 여부도 표시합니다. 필드 누락과 알 수 없는 네트워크 유형은 자동 시험에서 확인했습니다.
- **문자 동기화와 발송 확인.** 동시에 진행 중인 `syncID`가 남아 있으면 한 묶음이 커밋돼도 진행 상태를 유지합니다. 발송 확인은 현재 세션에서 등록한 `tempId`와 일치할 때만 화면에 적용합니다. 중복 또는 미등록 확인은 응답만 돌려주며, 빈 `tempId`는 오류로 응답합니다.
- **macOS 알림 센터.** 앱을 사용 중일 때도 휴대폰에서 새로 도착한 알림을 배너와 알림 센터에 표시합니다. 2026-11-13 macOS 알림 권한을 허용한 뒤 S25+ 로컬 시험 앱의 합성 알림으로 macOS 알림 센터 GUI **답장**(`reply from Notification Center`, `Local inline reply matches fixture: true`)과 **닫기**(`dismiss from Notification Center`, S25+ 활성 알림 목록 제거 및 삭제 증분 1건 수신)를 모두 확인했습니다. 앱 자체 배너(설정의 **앱 배너로 알림 표시**)는 트랙패드 두 손가락으로 오른쪽으로 밀면 닫힙니다. 시스템 배너처럼 배너만 닫고 알림 목록과 휴대폰 알림은 그대로 둡니다. 초기 스냅샷은 앱 목록에만 넣으며, 휴대폰의 삭제 증분은 재연결 후 앱 목록에 해당 행이 없어도 macOS의 대기·게시 알림을 정리합니다.
- **벨 울리기·클립보드 실기기 확인.** RelayHub 세션의 `휴대폰` 탭에서 **벨 울리기**와 **벨 끄기**를 각각 실행해 `Ring command start response: 1`, `Ring command stop response: 1`을 확인했습니다. 같은 세션에서 Mac 클립보드 변경 시 `Mac clipboard publication transport acknowledged`와 S25+의 `DRM request: res=4, req=1, path=/clipboard`(`Phone requested the Mac clipboard publication`)를 확인했습니다. 반대로 휴대폰에서 Mac으로 보내는 클립보드 게시는 휴대폰의 클라우드 신뢰 피어 목록을 기준으로 전달되므로 신뢰 목록이 비어 있으면 Mac에 도착하지 않습니다.
- **S25+→Mac 클립보드 실기기 확인.** 2026-11-18 Nano 연결 상태에서 S25+가 `copypaste_metadata`와 클립보드 게시를 보냈고, DRM `/clipboard` 응답에는 일반 텍스트 없이 `TEXT_HTML`(유형 3) 항목 하나만 있었습니다. 이전 빌드는 유형 2만 받아 로그 없이 버렸습니다. 현재 빌드는 `Clipboard text received (html=true): type=3 text=610 image=-1`을 기록했고 Mac 클립보드에 HTML과 생성한 일반 텍스트를 함께 넣습니다. 받을 수 있는 항목이 없으면 `Clipboard response had no usable item:` 뒤에 항목 유형과 크기만 기록합니다(내용은 기록하지 않음). 이후 이미지 항목(`IMAGE`, 유형 1) 수신을 추가했으며 성공 로그는 `Clipboard content received (text=…, html=…, image=…)`입니다. 큰 이미지를 위해 클립보드 조회 대기 시간은 30초입니다. 2026-11-18 S25+에서 복사한 JPEG 이미지(750,039바이트, `IMAGE` 단독 항목)를 Nano 연결로 받아 `Clipboard content received (text=false, html=false, image=true)`를 기록했고, Mac 클립보드에 PNG와 원본 JPEG가 들어간 것을 확인했습니다. 게시 수신부터 내용 도착까지 약 16초가 걸려 이전 10초 대기 시간으로는 실패했을 시간입니다. 휴대폰 게시를 받은 직후 세션이 끊겨 응답(ACK)을 돌려주지 못하면 이전 빌드는 그 복사를 버렸습니다. 현재 빌드는 게시 도착 시 `Clipboard publication received`를 기록하고 ACK 전에 세션이 끊기면 게시 ID를 다음 세션으로 넘겨 RelayHub 연결 직후 `Resuming clipboard publication from the previous session`과 함께 다시 조회합니다. 2분이 지난 게시는 조회하지 않습니다(`…expired`). Mac→휴대폰 이미지는 DRM `/clipboard` 응답에 `IMAGE`(유형 1) 항목 하나를 `image_bytes`(필드 3)로 담아 보냅니다. 휴대폰이 보내는 이미지 응답과 같은 형태입니다. 메모리에는 최신 이미지 한 건만 30초 동안 보관합니다. 2026-11-18 S25+ 시험에서 3.1 MB JPEG를 그대로 보내자 Nano가 1 KB 조각을 하나씩 ACK를 기다리며 보내는 동안 상태 확인이 두 번 시간 초과되어 재연결됐고 휴대폰 클립보드에는 반영되지 않았습니다. 휴대폰이 보내는 이미지 크기 기준(1 MiB 이하)에 맞춰 Mac도 1 MiB 이하로 축소해 보내도록 바꿨습니다. 휴대폰 수신 쪽은 이미지 항목 1건만 수락해 클립보드에 반영합니다. Nano DCG 조각 ACK 대기는 2 ms 간격으로 확인하고, 64 KB 이상이거나 실패한 Nano DRM 응답은 크기·소요 시간 또는 오류를 기록합니다. 1 MiB 기준 적용 후 첫 시도(962,572바이트)는 7.8초 만에 휴대폰의 URCP 확장 ACK 패킷 하나를 해석하지 못해 Nano 세션 전체가 닫히며 실패했습니다. 확장 ACK 블록의 개수 바이트는 상위 비트가 4바이트 필드의 유무를, 하위 7비트가 비트맵 길이를 나타냈습니다(실측 `0x92`·`0x95`는 4바이트 필드 포함, `0x15`는 미포함, 세 경우 모두 이 해석에서 Mux 프레임이 정확히 170바이트). 파서는 하위 4비트만 읽고 4바이트 필드를 항상 건너뛰었습니다. Swift와 Node 참조 파서를 이 규칙으로 고치고 실측 헤더 세 개를 시험에 추가했습니다. 또 PT 35 비Blob 프레임 하나를 해석하지 못해도 세션을 닫지 않고 그 프레임만 버리며 프레이밍 메타데이터만 기록합니다(16개 연속이면 종료). 이후 같은 이미지를 RelayHub와 Nano로 각각 보냈고 Nano 응답은 9,273 ms 만에 전송 완료(`Nano /DeviceResourceManager response acknowledged (962572 bytes, 9273 ms)`)됐습니다. Office처럼 텍스트를 복사할 때 그림 미리보기를 함께 넣는 앱은 텍스트가 첫 형식이므로 텍스트로 보냅니다. 이 경로는 단위 시험(유효 시간)만 통과했고 세션 끊김을 실기기에서 재현하지는 않았습니다. Mac과 연결이 끊긴 동안 휴대폰에서 복사한 내용을 휴대폰이 재연결 후 다시 게시하는지는 확인하지 않았습니다.
- **사진·파일 및 재실행 확인.** RelayHub 썸네일 응답이 본문 요청 ID를 생략하는 경우에도 전송 계층 요청 상관으로 정상 표시를 확인했습니다. Xcode 서명 빌드를 새로 빌드해 다시 실행했을 때 로그인·QR·키체인 암호 프롬프트 없이 저장된 대화 목록과 커서 4개 전송, 알림·권한 수신이 자동으로 이어졌습니다.
- **2026-11-13 파일·알림 후속 확인.** 사진과 파일 탭이 같은 목록 요청을 이어서 사용하도록 변경했습니다. S25+와 RelayHub로 연결한 채 파일 탭에서 사진 탭으로 옮겨 썸네일을 확인하고 파일 목록으로 돌아왔습니다. 다운로드 취소 시 모의 피어가 전송을 멈춘 상태에서도 부분 파일이 지워지고 기존 파일은 보존되는 것을 확인했습니다. 실제 S25+에서 초기 알림 43행을 적용할 때 실시간 변경은 0건이었고, 이후 별도 증분에서 변경 1건을 적용했습니다. 이 기록은 알림 목록 반영까지 확인한 것입니다.
- **알림 권한 상태 처리와 DCG 제외 범위.** macOS 알림 권한이 거부된 경우 휴대폰 탭의 **알림 설정 열기** 버튼으로 시스템 설정을 열고, 앱 재활성화 또는 재실행 시 `Mac 알림 허용됨` 상태를 반영합니다. Microsoft `/DeviceAuthProxy/GetDeviceInfoList` HTTP 429 장애 동안 Nano 직접 연결, 원본 다운로드, 양방향 파일 공유는 라이브 S25+ 검증 범위에서 제외하며 모의 피어(`--nano-loopback`)와 장애 전 실기기 기록으로 검증 상태를 유지합니다. Mac 재부팅 후 `SMAppService`·키체인 재연결은 실제 재부팅 시점에 확인할 수 있습니다.
- **인라인 답장 실기기 확인.** 2026-11-13 PhoneLinkMac의 알림 탭과 macOS 알림 센터에서 S25+ 로컬 시험 앱의 `RemoteInput` 알림에 각각 답장했습니다. 기존 `PL` 등록의 RelayHub 연결에서 휴대폰 응답을 받았고, USB 로그로 시험 앱에 도착한 문자열이 고정 시험 문구와 정확히 일치함을 확인했습니다. 외부 수신자에게 메시지를 보내지 않는 시험입니다.
- **휴대폰·Mac 양방향 알림 제거.** 2026-11-13 S25+에서 별도 합성 알림을 생성해 macOS 알림 센터 API 접수를 확인했습니다. USB로 해당 알림을 휴대폰 활성 목록에서 일시 제거하면 RelayHub 삭제 증분 1건이 도착해 PhoneLinkMac 목록에서 해당 항목이 사라지고, 반대로 macOS 알림 센터에서 시험 알림을 닫으면 `dismiss from Notification Center` 응답과 함께 S25+ 활성 목록에서도 제거됨을 확인했습니다.
- **알림 동작 출처 확인.** 앱 알림 탭과 macOS 알림 센터에서 시작한 답장·닫기를 통합 로그에서 각각 `from app`, `from Notification Center`로 구분합니다. macOS 알림 센터 콜백은 휴대폰 응답 또는 오류까지 기다립니다. 로그에는 동작과 결과만 기록합니다. 알림 게시가 처리되는 도중 휴대폰에서 삭제 신호가 오면 대기·게시 알림을 다시 정리합니다.
- **저장된 전송 결과 재대조.** S25+가 USB에 연결된 상태에서 이전 Nano 세션의 결과물을 다시 확인했습니다. Mac의 7,860바이트 다운로드와 S25+ 원본의 SHA-256이 일치했고, 기존 `PL` 등록으로 Mac에서 보낸 60바이트 파일의 SHA-256도 휴대폰에서 일치했습니다. 이번 확인은 저장된 결과물 대조이며 당시 전송과 현재 RelayHub 세션의 검증을 구분합니다.
- **Mac 상태 응답 초기 시험.** `/remotedevicestatus`의 배터리·충전·Wi-Fi, 이더넷·절전·데이터 사용량 기준 연결, 상태 정보 없음 응답을 각각 DRM 기준 바이트와 대조했습니다. Nano 모의 피어를 포함한 자동 시험 26개와 Xcode 빌드·서명 검증이 통과했습니다. 당시 휴대폰 표시는 확인하지 않았으며, 2026-12-07 후속 수정 뒤 S25+에서 배터리 85%와 Wi-Fi 표시를 확인했습니다.
- **Mac 배경화면 응답 시험 (2026-12-04).** `/wallpaper`와 `/wallpaper?…`는 요청마다 `NSWorkspace.desktopImageURL(for:)`로 주 디스플레이의 배경을 조회합니다. macOS 27.2에서 WallpaperMachine의 3420×2214 포스터가 DRM 응답의 791×512 JPEG(`status=1`, `wallpaper_type=1`, `id=0`)로 변환되는 것을 확인했습니다. 자동 시험에서 원본 비율, 512픽셀보다 작은 이미지, EXIF 회전, 단색 RGB 문자열과 실패 응답의 기준 바이트를 검증했습니다. Android의 PC 카드 표시는 실기기 확인이 남아 있습니다.
- **경로 없는 배경화면 요청.** DRM의 `WALLPAPER GET`(`resource_type=5`, `request_type=1`)은 `resource_path`가 생략되거나 빈 문자열이면 `/wallpaper`로 처리합니다. 자동 시험에서 두 표현과 명시 경로를 확인했습니다. `received /DeviceResourceManager` 로그는 RelayHub 또는 Nano 수신 시점에, `DRM request` 로그는 리소스·요청 유형과 원본 경로 필드 상태(`pathField`)를 해석한 뒤에 기록합니다. 2026-12-04 15:17~15:19 KST에 새 빌드를 재실행하고 CrossDevice 연결 뒤 S25+에서 **Windows와 연결** 홈을 열었습니다. 관측 구간의 `/DeviceResourceManager` 수신과 `resource_type=5` 요청은 모두 0건이었습니다.

*(메인테이너 전용·선택)* 별도 이웃 작업 폴더(`../phone-link-offline`)가 함께 있는 환경에서는 `Export-SwiftFixtures.mjs`로 인증서 TBS, SRTP, URCP, DCG, SignalR, Mux 및 ContextSource 기준값을 재생성할 수 있으며, `--nano-loopback`은 해당 폴더의 Node 모의 피어를 로컬에서 실행해 시작 프로브, InternalMessaging 생성 결과·검증 응답, DCG ACK 유실, 변조·중복, 순서가 바뀐 큰 응답, Mux 조각 재개와 파일 전송을 검증합니다.

### S25+ 인라인 답장 재현

Android SDK와 JDK가 설치된 Mac에서 USB로 연결한 시험 휴대폰에 아래 명령을 실행합니다. 시험 앱은 `RemoteInput` 알림 한 건을 게시합니다.

```sh
sh Tests/AndroidNotificationFixture/build.sh
adb install -r -g .build/notification-acceptance/fixture.apk
adb shell am start -W -n dev.seokjong.phonelink.acceptance/.FixtureActivity
```

`PhoneLinkMac reply fixture`에 `PL-REPLY-CHECK`로 답장한 뒤 `adb logcat -d -s PLAcceptanceFixture:I '*:S'`에서 `Local inline reply matches fixture: true`를 확인합니다. 시험 앱은 고정 문구와 일치하는지만 기록합니다. 시험을 마치면 `adb uninstall dev.seokjong.phonelink.acceptance`로 제거할 수 있습니다.
