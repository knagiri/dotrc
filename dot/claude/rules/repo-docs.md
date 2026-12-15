## repo の doc の役割分担

置き場所ではなく役割を規定する（既存 repo では置き場所の慣習に従う）。役割を混ぜると入口の見通しが悪化し、正典が割れて片方だけ腐る。

- **README**: 開発者向けの入口（目的・doc index・開発準備手順）。詳細な意思決定・前提・経緯は原則書かず各 doc へリンクする。
- **CLAUDE.md**: その repo の AI agent 方針とユーザー・agent の権限境界（自律可 / 承認要 / 人間専任）。global rule の複写や開発準備手順（README の役割）は書かない。
- **設計 doc**: 設計判断・理由・前提の「現時点で正しい状態」を書く。経緯の物語にせず、必要なら経緯 doc へリンクする。判断した時点の記録として残す doc（ADR 等）との分け方と、役割ごとの粒度は `doc-authoring.md` 観点 0。
- **経緯・incident**: 何が起きどう判断したかの不変記録。設計 doc や規約から参照される側に置く。
- **baseline の欠けた repo**: remote・PR フロー・CI が欠けていると気づいたら `repo-baseline` skill の適用を提案し、ユーザー承認後に実行する（欠けたままだと PR 前提の `session-scope.md` §5 の委譲・CI merge が成り立たず main 直 commit になりやすいため）。実例: dotrc/docs/incidents/main-commit-without-pr-flow.md
