# Contributing to pc-setup

`pc-setup` は実環境の再現性を維持する repository です。変更では「その場で動く」だけでなく、fresh environment から同じ状態へ到達できることを優先します。

## Workflow

このリポジトリの開発には [release-driven プロファイル](organization/profiles/release-driven-solo.md) を適用します。

- `main`: released/integrated state
- `release-x-y-z`: sprint integration branch
- `<issue-number>`: ticket branch
- 1 top-level Issue = 1 ticket branch = 1 ticket PR
- ticket PR は通常 target release branch を base にする
- release PR のみが `main` を更新する
- PR は merge commit で land する
- squash merge / rebase merge は使用しない
- ticket-class PR（Issue 番号 branch → release branch。先行 ticket branch を base にする stacked PR を含む）は readiness / quality gate 通過後に agent が自律 landing できる。ただし release candidate freeze 中は landing を保留する（frozen release branch の SHA が変わり release gate の再実行が必要になるため）。release-class PR（`release-*` → `main`）の merge には explicit human authorization が必要（`github-delivery` skill の分類に従う）

## Documentation changes

セットアップ手順を変更するときは、最低限次を確認します。

1. その tool は実際の環境で使うものか。
2. official installation source はどこか。
3. install channel は latest stable 追従か、version pin か。
4. authentication / secret は repository 外に維持されるか。
5. bootstrap を再実行して既存設定を壊さないか。
6. verify で desired state を観測できるか。
7. 長寿命な判断なら ADR が必要か。

## Validation

Shell:

```bash
./scripts/ci.sh
```

NixOS profile:

```bash
nix flake check --no-build ./platforms/nixos
```

実機では対象 platform の verify も実行します。

```bash
./platforms/ubuntu-wsl/verify.sh
./platforms/nixos/verify.sh
```

外部 installer、ログイン、WSL host integration、physical NixOS host の bootability は GitHub Actions だけでは証明できません。実機でしか確認できないものは、その境界を documentation に明記します。

## Secrets

次を commit しません。

- `.env` / API key
- GitHub token
- Claude / OpenCode provider credentials
- SSH private key
- browser cookie
- cloud credential
- machine-specific auth database

credential の保存場所を documentation に記す場合も、値そのものは記録しません。

## ADR

長期的な setup 方針は `docs/adr/ADR-NNNN.md` に記録します。既存 ADR を revise / supersede する場合は、新旧 ADR の両方から追跡できるようにしてください。
