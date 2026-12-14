# Agent process mitigation compatibility (Issue #536)

Windows 11 (build 29716) 上で coding agent の実行経路に
`PROCESS_CREATION_MITIGATION_POLICY2_ENFORCE_REDIRECTION_TRUST` が有効であり、
agent 配下のプロセスは **directory reparse point (symlink / junction) を
traverse できない**。file symlink は traverse できる。

この文書は観測事実と互換性契約の正本。調査日: 2026-12-15。

## 環境

| 項目 | 値 |
| --- | --- |
| OS | Windows 11 build 29716 |
| devin CLI | 3000.17.16 (fd34b432f577), `npm-devin` mise install |
| herdr | 0.9.5 (`github-herdrdev-herdr`), daemon は WMI 経由で session 0 spawn |
| 観測対象 | dotfiles PR #374 / Issue #359・#375 の実機検証で発見 |

## Mitigation の伝播規則 (実測)

`Get-ProcessMitigation` の `Redirection Trust / Enforce` を process 単位で採取。

| 経路 | RedirectionTrust |
| --- | --- |
| Scheduled Task 直下の powershell | OFF |
| Scheduled Task → `Win32_Process.Create` の子 | OFF (caller の policy を継承) |
| agent shell 内から `Win32_Process.Create` した子 | ON (caller が ON なら子も ON) |
| devin.exe / herdr client / 配下の全 bash・conhost・pwsh | ON |
| herdr daemon (WMI spawn, session 0) | OFF |
| Codex / ChatGPT app 配下 | OFF |
| 通常 terminal (WindowsTerminal → pwsh) | OFF |
| opencode.exe / mace.exe (agent tree 内) | ON |

結論:

- mitigation は **process 単位で継承**され、WMI `Win32_Process.Create` は
  **呼び出し側の policy を子へ伝播**する (clean caller → clean child を実測)。
- `WmiPrvSE` / Task Scheduler 自体は mitigation を付与しない。
- herdr 0.9.5 の source (`herdrdev/herdr`) には mitigation / reparse 関連の
  code が存在しない。daemon も OFF。
- devin.exe (Rust, 261MB) は `CreateProcessW` /
  `InitializeProcThreadAttributeList` / `UpdateProcThreadAttribute` を
  import しており、`SetProcessMitigationPolicy` は import していない。
  つまり devin は **自身の mitigation を変更できず**、子 process へ
  attribute 経由で policy を付与する構造と整合する。ただし
  「devin が ENFORCE_REDIRECTION_TRUST を子へ明示付与している」ことの
  最終証明は binary 解析か vendor 確認が必要 (下記「未確定事項」)。
- 全ての ON process tree の共通祖先は devin.exe だが、最上位の
  ON 祖先 process は既に終了しており、**誰が最初に ON を付けたかは
  live state からは確定できない**。opencode / mace も ON であり、
  herdr pane 経由で devin tree 内にいる可能性が高い。

## Read-through matrix (agent shell, RedirectionTrust=ON)

`~/.dotfiles` に link.ps1 で配備された実リンクに対する実測:

| path | 種別 | agent からの read |
| --- | --- | --- |
| `~/.gitconfig` | file symlink | OK |
| `~/.config/git/ignore` | file symlink | OK |
| `~/.claude/CLAUDE.md` | file symlink | OK |
| `~/.codex/AGENTS.md` | file symlink | OK |
| `~/.dsh` | directory symlink | **FAIL (Permission denied)** |
| `~/.config/agy` | directory symlink | **FAIL** |
| `~/vimfiles` | directory symlink | **FAIL** |
| `%LOCALAPPDATA%/nvim` | directory symlink | **FAIL** |
| `Code/User/snippets`, `Cursor/User/snippets` | directory symlink | **FAIL** |
| 実 directory への junction (対照実験) | junction | **FAIL** |
| 実 file への symlink (対照実験) | file symlink | OK |

同一 reader・同一作成時刻の file/dir リンクで結果が分かれるため、
「creator trust」ではなく **reparse point が directory を指すかどうか** が
分岐条件と判断できる。junction も同様に block されるため、
deployment 側で junction へ置き換える回避策は存在しない。

Scheduled Task / 通常 user process からは全リンクを正常に read できる
(`dotfiles-verify-plan` task による `script/link`・`script/check` 実績)。

## 互換性契約 (Decision)

1. **配備・検証・収束は agent tree の外で行う**。Windows では
   Scheduled Task 経路 (既存の `dotfiles-verify-plan` 型) が正規 route。
   agent が deployment entry (`script/link`, `link.ps1 -Apply`,
   `snippet-sync.py link`, `claude-settings compose`, `bootstrap`) を
   実行することは、mitigation 下では read-back 検証が成立しないため
   非対応とする。dotfiles#375 の worktree 拒否と併せ、
   「誰が・どの checkout から deploy するか」の契約は pc-setup#537 で扱う。
2. **agent が必要とする設定は file symlink か実 path で提供する**。
   現状 agent 関連で directory link に依存するのは `.dsh` と
   `.config/agy` のみ。各 tool が config dir の env override を持つかは
   未確認であり、持たない場合は agent 経路では当該 CLI の config を
   読めないことを **unsupported route として明記**する
   (利用可能を偽らない)。
3. **security mitigation の迂回・無効化は行わない**。agent tree 外での
   実行、env var による実 path 指定、vendor 正規設定の利用は
   mitigation を弱めない。`ENFORCE_REDIRECTION_TRUST` の解除、
   別 session / 外部 task の転用、権限昇格は解決策としない。
4. **vendor 確認を求める**。devin.exe が子 process に
   ENFORCE_REDIRECTION_TRUST を付与しているか、directory symlink の
   traverse 不可が意図された範囲か、supported な opt-out / config が
   あるかを Cognition へ確認する (下記「Vendor への確認事項」)。

## Vendor への確認事項 (devin CLI)

- Windows の agent tool shell / hook / MCP server 等の子 process に
  `PROCESS_CREATION_MITIGATION_POLICY2_ENFORCE_REDIRECTION_TRUST` を
  付与しているか。付与している場合、それは `--sandbox` 非対応の
  Windows での意図的な isolation か。
- directory symlink / junction の traverse が block されるのは
  意図された範囲か。file symlink は許可される非対称は仕様か。
- supported な opt-out、または agent が directory-link 配備された
  user config を利用するための正規経路 (例: mitigation を継承しない
  subprocess の起動方法) があるか。

## 再現手順

```powershell
# 自 process の Redirection Trust を確認
$m = Get-ProcessMitigation -Id $PID
$m | Out-String   # "Redirection Trust: Enforce : ON/OFF"

# clean baseline: Scheduled Task から同じ probe を実行すると OFF
# agent tree 内から Win32_Process.Create すると caller の policy を継承
```

probe script: `platforms/windows-11/agent-compat/get-mitigation.ps1`

## 未確定事項 / 残存 blocker

- 最初に ON を付与した process は終了済みで特定不能。devin.exe が
  子への attribute 付与を行う可能性が高いが、binary 解析または
  vendor 確認が必要。
- `.dsh` / `.config/agy` を必要とする agent の具体的利用経路
  (どの agent がこれらを読むか) の棚卸しが未実施。
- mitigation の導入元が devin でない可能性 (例: herdr pane を
  作る上位 process、PC セキュリティ製品) は排除しきれていない。
  ただし codex (ChatGPT app) が OFF であることから、全 process 共通の
  OS 強制ではない。
