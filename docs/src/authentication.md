# SFTP・SMB の認証

接続ごとに `~/.config/dimhop/config.toml` に `[[remote]]` を一つ追加します。下の例のホスト名、ユーザー名、パスを自分の環境に置き換えてください。

| 使いたい認証 | `type` | `auth` | 用意するもの |
| --- | --- | --- | --- |
| [SSH エージェント](#sftp-エージェント) | `sftp` | `agent` | エージェントに登録した鍵 |
| [SFTP パスワード](#sftp-パスワード) | `sftp` | `password` | サーバーのパスワード |
| [秘密鍵・SSH の Host 別名](#sftp-鍵ファイルと-ssh-設定) | `sftp` | `key` / `openssh` | 鍵ファイル／SSH 設定 |
| [Kerberos](#smb-kerberos) | `smb` | `kerberos` | 有効なチケットとレルム設定 |
| [SMB パスワード・ゲスト](#smb-パスワードとゲスト) | `smb` | `password` / `guest` | アカウント／ゲスト共有 |

## SFTP エージェント

`ssh-add -l` で使いたい鍵が表示されるか確認します。未登録なら `ssh-add ~/.ssh/id_ed25519` で追加します。

```toml
[[remote]]
id = "work"
type = "sftp"
auth = "agent"
host = "sftp.example.net"
user = "alice"
remote_path = "/srv/work"
```

組み込み SFTP は `~/.ssh/known_hosts` でサーバーのホスト鍵を照合します。初回はターミナルで同じホスト・ポートに接続し、管理者から得た指紋を確認します。別ファイルを使う場合は `known_hosts` に指定します。

Finder から起動する dimhop はアプリに渡された `SSH_AUTH_SOCK`、続いてログインセッションのソケットを参照します。ターミナル専用のエージェントなら、下の OpenSSH 方式で `IdentityAgent` を指定できます。[rclone の SSH 認証](https://rclone.org/sftp/#ssh-authentication)

## SFTP パスワード

この方式も `~/.ssh/known_hosts` を使います。初めて接続するホストの鍵は、上のエージェントと同じ手順で登録します。

```toml
[[remote]]
id = "work-password"
type = "sftp"
auth = "password"
host = "sftp.example.net"
user = "alice"
remote_path = "/srv/work"
```

1. TOML を保存します。すぐに反映するには「設定」→ **再読み込み**。
2. 「設定」→「同期」→ 接続名の横の **パスワード** を押します。
3. パスワードを入力して **キーチェーンに保存**。接続先の **今すぐ同期** で確認します。

![接続用パスワードの入力欄と「キーチェーンに保存」ボタン](images/credentials.png)

## SFTP 鍵ファイルと SSH 設定

**鍵ファイルを直接使う**場合は、エージェントの例で `auth` を `"key"` に変更し、`key_file = "~/.ssh/id_ed25519"` を追加します。パスフレーズ付きの OpenSSH 鍵はエージェントに登録できます。

**ターミナルで `ssh office` を使っている**場合は、同じ別名を指定できます。ユーザー名、ポート、鍵、踏み台は OpenSSH が読みます。dimhop は登録済みのホスト鍵を照合し、対話用の `RemoteCommand` と端末割り当てを無効にして SFTP を起動します。[OpenSSH の設定](https://man.openbsd.org/ssh_config)

```toml
[[remote]]
id = "office"
type = "sftp"
auth = "openssh"
host = "office"
remote_path = "projects"
# ssh_config = "~/.ssh/config"
```

## SMB Kerberos

**1. チケットを取得します。** 次は専用のファイルに保存する例です。組織の Kerberos 設定と、実際のレルム名・アカウントを使います。

```sh
kinit -c "FILE:$HOME/.config/dimhop/krb5cc-work" alice@EXAMPLE.NET
klist -c "FILE:$HOME/.config/dimhop/krb5cc-work"
```

**2. 同じキャッシュを接続先に指定します。** `host` には SMB サービスに登録されたホスト名、`remote_path` には共有名から始まるパスを使います。

```toml
[[remote]]
id = "office-share"
type = "smb"
auth = "kerberos"
host = "files.example.net"
remote_path = "Projects"
kerberos_ccache = "~/.config/dimhop/krb5cc-work"
# spn = "cifs/files.example.net"
```

| 項目 | 確認すること |
| --- | --- |
| チケット | `klist -c …` の有効期限。期限切れなら同じ `kinit` を再実行 |
| キャッシュ形式 | ファイルパス、`FILE:/絶対パス`、`DIR:/絶対パス`。macOS の `API:` キャッシュを使っている場合は上の手順でファイルを作る |
| キャッシュを省略した場合 | rclone がアプリに渡された `KRB5CCNAME` または既定のファイルを参照 |
| レルム設定 | rclone は `/etc/krb5.conf`、またはアプリに渡された `KRB5_CONFIG` のファイルを読む |
| サービス名 | 特定のサービス名を指定するよう管理者に案内された場合は `spn` を設定 |

チケットの取得は Mac で行います。dimhop の「パスワード」欄への入力は不要です。[rclone の SMB Kerberos 設定](https://rclone.org/smb/#smb-use-kerberos)

## SMB パスワードとゲスト

```toml
[[remote]]
id = "nas"
type = "smb"
auth = "password"
host = "nas.example.net"
user = "alice"
remote_path = "Shared/Photos"
# domain = "WORKGROUP"
```

パスワードは SFTP と同じく「設定」→「同期」で保存します。ゲスト共有は `auth = "guest"` に変え、`user` 行を外します。家庭内と外出先で宛先を変える場合は、`host` に共通の DNS 名を使えます。
