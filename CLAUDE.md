# AllPlayer 작업 규칙

- **푸시 후 CI 통과하면 `main` 에 올린다**: 작업은 브랜치에서 하고 PR 을 연다(`main` 에는 직접 푸시하지 않는다).
  GitHub Actions 가 모두 성공하면 사용자 확인을 다시 묻지 않고 `main` 에 머지한다
  (`gh api -X PUT repos/mrnoh99/allplayer/pulls/<번호>/merge -f merge_method=merge`). 실패하면 원인을 고치고 다시 올린다.
  머지가 권한으로 막히면 우회하지 말고 사용자에게 알린다.
- **빌드 번호 자동 증가**: 앱에 영향을 주는 변경을 커밋할 때마다 커밋 전에 `scripts/bump-build.sh` 를 실행해
  빌드 번호(`CURRENT_PROJECT_VERSION`)를 1 올리고 같은 커밋에 포함한다. (문서만 바꾸는 커밋은 제외)
- 소스 파일을 추가·삭제하면 `scripts/add-sources.py <폴더>` 로 `AllPlayer.xcodeproj` 에 등록한다(xcodegen 이 없다).
- 사용자 안내와 커밋 외 문서는 한국어로 쓴다. "CI 통과"와 "기기에서 확인됨"을 구분해서 보고한다.
- 짝 앱 **AllPlayerRemote**(mrnoh99/AllPlayerRemote)와 프로토콜(`Sources/Protocol`, `Sources/AppleMusic/Messages.swift`)을 맞춘다.
