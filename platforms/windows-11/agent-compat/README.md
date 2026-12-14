# Agent process mitigation compatibility (Issue #536)

Windows 11 (build 29716, Dev channel) 上で coding agent の実行経路に
`PROCESS_CREATION_MITIGATION_POLICY2_ENFORCE_REDIRECTION_TRUST` が有効。
この mitigation が有効な process は、**自身の開始以降に作成された
reparse point (symlink / junction) を native API では traverse できない**。
mitigation が無効な process (Scheduled Task、通常 user process、
Codex/ChatGPT app) は全ての link を問題なく読める。

この文書は観測事実と互換性契約の正本。初版 (PR #538) の
「file symlink は可・directory symlink のみ不可」という結論は
**誤り**であり、native read による再計測で訂正した。調査日: 2026-12-15。

## 環境

| 項目 | 値 |
| --- | --- |
| OS | Windows 11 build 29716 (Dev), 最終 boot 2026-12-12 17:55 |
| devin CLI | 3000.17.16 (fd34b432f577), `npm-devin` mise install |
| herdr | 0.9.5 (`github-herdrdev-herdr`), daemon は WMI 経由で session 0 spawn |
| Developer Mode | `AllowDevelopmentWithoutDevLicense=1` (非昇格での symlink 作成は可能) |

## Mitigation の伝播規則 (実測)

`Get-ProcessMitigation` の `Redirection Trust / Enforce`:

| 経路 | RedirectionTrust |
| --- | --- |
| Scheduled Task 直下の powershell / pwsh | OFF |
| agent shell 内から `Win32_Process.Create` した子 | ON (caller の policy を継承) |
| Scheduled Task → `Win32_Process.Create` の子 | OFF (caller の policy を継承) |
| devin.exe / herdr client / 配下の全 bash・conhost・pwsh | ON |
| herdr daemon (WMI spawn, session 0) | OFF |
| Codex / ChatGPT app 配下 | OFF |
| 通常 terminal (WindowsTerminal → pwsh) | OFF |
| opencode.exe / mace.exe (agent tree 内) | ON |

- mitigation は process 単位で継承され、WMI `Win32_Process.Create` は
  **呼び出し側の policy を子へ伝播**する (clean caller → clean child を
  Scheduled Task 経由で実測)。
- `WmiPrvSE` / Task Scheduler 自体は mitigation を付与しない。
- herdr 0.9.5 の source (`herdrdev/herdr`) に mitigation / reparse 関連の
  code は存在しない。
- devin.exe (Rust) は `CreateProcessW` /
  `InitializeProcThreadAttributeList` / `UpdateProcThreadAttribute` を
  import し、`SetProcessMitigationPolicy` は import しない。
  「devin が子 process に attribute 経由で policy を付与する」構造と
  整合するが、最終確認は vendor 回答待ち。

## Read-through matrix (再計測・native API)

判定は **native reader** (powershell `Get-Content`/`Get-ChildItem`、
`git.exe` 等) で行う。MSYS/Cygwin の `cat`/`head`/`ls` は reparse point
を userspace で解決するため mitigation の影響を受けず、
**この判定には使えない** (初版の計測がこれに汚染されていた)。

| link 作成時期 | 作成経路 | agent (ON) からの native read |
| --- | --- | --- |
| 2026-12-11 以前 (boot 前) | 不明 (通常配備) | **OK** |
| 2026-12-14 20:58 | agent shell `link.ps1 -Apply` | FAIL |
| 2026-12-15 00:37-00:40 | agent shell `snippet-sync.py link` | FAIL |
| 2026-12-15 02:44 | Scheduled Task → pwsh `link.ps1 -Apply` | FAIL |
| 2026-12-15 02:45 | Scheduled Task → pwsh/cmd で Temp link 作成 | FAIL |
| 同上 (Scheduled Task reader) | OFF process | **全て OK** |

- file symlink / directory symlink / junction の**種別は無関係**
  (file も dir も同じく FAIL)。初版の「file は可」は MSYS 計測の誤り。
- 作成者の mitigation 状態・作成 API (New-Item / mklink / python)・
  作成場所 (profile / Temp) も**全て無関係**。Scheduled Task
  (RedirectionTrust=OFF) が作った link も agent からは読めない。
- reparse data (`fsutil reparsepoint query`) は正常/異常 link で
  構造的に同一。trust 情報は reparse buffer には存在しない。

## 作成時期と boot の相関 (最有力仮説)

- 最終 boot: 2026-12-12 17:55
- agent から読める link: 全て boot **以前**に作成
- agent から読めない link: 全て boot **以降**に作成

`ENFORCE_REDIRECTION_TRUST` が「boot 時点で存在した reparse point のみを
trusted とする」(あるいは同等の baseline を保持する) 実装である可能性が
高い。この仮説が正しければ **OS 再起動で現在の全 link が trusted に
戻る**。未検証: 再起動が必要なため実施していない。

代替仮説 (未排除):

- 昇格プロセス (SeCreateSymbolicLinkPrivilege を admin 権限で行使) が
  作った link のみ trusted — boot 前の link が昇格作成だった可能性。
  非昇格の Scheduled Task / agent / dev-mode 作成は全て untrusted。
  検証には昇格が必要 (UAC)。
- Windows Dev build 29716 の insider 変更で reparse trust の
  適用条件が変わった可能性。

## 互換性契約 (Decision、ADR-0037 を訂正)

1. **配備・検証・収束は agent tree の外で行う** (変更なし)。
   Scheduled Task 経路が正規 route。ただし agent tree 外で作成しても
   agent からは読めないため、配備と agent 利用は**経路分離**が必要。
2. **agent がネイティブに読む必要のある設定は symlink 以外で提供する**。
   agent の tool shell が native API で読む対象は symlink を使えない。
   - git: `GIT_CONFIG_GLOBAL` で deployment checkout 内の
     managed 実 file または shim を直接指定可能。
     - per-command: `GIT_CONFIG_GLOBAL=C:/Users/rebui/.dotfiles/home/git/gitconfig`
     - 恒久化 (本機): user 環境変数 `GIT_CONFIG_GLOBAL` を
       `C:\Users\rebui\.gitconfig.agent-shim` (実 file、
       `[include] path = <checkout>/home/git/gitconfig` のみを持つ
       machine-local shim) に設定済み。新規 logon / agent session
       から有効。managed gitconfig は `~/.gitconfig.local` を
       include するため hooksPath / excludesFile / user identity も
       全て解決される (2026-12-15 実測: `git status` / `git config` 正常)。
     いずれも mitigation の迂回ではなく、git の正式な config 解決経路の利用。
   - その他の agent 設定 (`.codex/AGENTS.md`、`.config/opencode/`、
     `.pi/agent/`、`.dsh`、`.config/agy`) は、読む agent 自体が
     mitigation 下にある場合に限り影響。Codex (ChatGPT app) は OFF で
     無影響。opencode/mace/dsh/agy を agent 配下で使う場合は
     unsupported route として明記する。
3. **security mitigation の迂回・無効化は行わない** (変更なし)。
   MSYS/Cygwin tool は mitigation の影響を受けないが、これは
   vendor が提供する runtime の通常動作であり、明示的な回避策として
   推奨・文書化はしない。
4. **根本解消の候補は 2 つ**。いずれもユーザー操作または vendor 対応が必要:
   - **OS 再起動**: boot-baseline 仮説が正しければ全 link が trusted に戻る。
     再起動後に `get-mitigation.ps1 -TestPath` で検証する。
   - **昇格プロセスでの link 作成**: 昇格仮説が正しければ、昇格
     Scheduled Task / 管理者 shell での配備が恒久策になる
     (pc-setup converge の配備経路設計に影響、pc-setup#537 関連)。
   - vendor (Cognition) へ「agent 子 process への
     ENFORCE_REDIRECTION_TRUST 付与が意図か」「reparse trust の
     正確な semantics と supported な opt-out」の確認を求める。

## 再現手順

```powershell
# 自 process の Redirection Trust
powershell -NoProfile -File platforms/windows-11/agent-compat/get-mitigation.ps1

# native read-through (agent tree 内で実行)
powershell -NoProfile -File platforms/windows-11/agent-compat/get-mitigation.ps1 -TestPath 'C:\Users\rebui\.gitconfig'

# OFF baseline: 同じ probe を Scheduled Task から実行すると全 link が読める
```

probe script: `platforms/windows-11/agent-compat/get-mitigation.ps1`

## 未確定事項 / 残存 blocker

- boot-baseline 仮説と昇格仮説の判別には再起動または昇格作成の実験が必要。
- 最初に ON を付与した process は終了済みで特定不能。devin.exe が
  子への attribute 付与を行う可能性が高いが未確定。
- agent 配下で動く `.dsh` / `.config/agy` / opencode 系 agent が
  それらの config を必要とするかの棚卸しは未実施。
