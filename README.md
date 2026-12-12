> [!CAUTION]
> **実用非推奨 / 技術検証の記録用リポジトリです（Do Not Use in Production）**
>
> 本リポジトリは、Zenn記事における技術検証の記録として公開しているものです。**実際のマルチプレイ運用や再現目的での利用は推奨しません。**
>
> - **環境への永続的な悪影響リスク:** 筆者の環境では本検証の実施後、VMのリセット周期が約5分間隔まで短縮され、サーバーを停止した後も元の周期に戻らなくなりました。
> - **利用規約・アカウント制限リスク:** このような用途は想定外の利用や高負荷とみなされる可能性があり、Metaの運用上の判断または利用規約（Muse利用規約の補足条項・Meta AI利用規約・Meta利用規約等）に基づき、機能制限や **Museおよび関連するMeta社製品のアカウント一時停止・無効化** につながる恐れがあります。普段使いのアカウントでの試行は避けてください。
> - **目的について:** 本リポジトリはセキュリティ機構や利用制限の回避を推奨・助長するものではなく、許可されたEgressプロキシ経由での動作検証記録です。
> - **免責事項:** 本リポジトリの内容を参照・実行したことで生じたいかなる損害やアカウント制限についても、作者は一切の責任を負いません。すべて自己責任で扱ってください。

# muse-mc-fabric

Muse Secure VM（Ubuntu 24.04 x86_64・アウトバウンド HTTP プロキシ限定・インバウンド不可・予告なし VM リセット環境）上で、**Minecraft 26.3（Fabric）+ Eclipse Temurin Java 25 + Cloudflare Named Tunnel + AI コンパニオン（`!muse`・定時ダイジェスト）** を安定構築・自動復旧するためのセットアップ＆運用リポジトリです。

## 主な特徴

- **コード / ランタイム / 秘密情報の完全分離**
  Git 管理下のコード（`repo/`）と、サーバー本体・ワールド（`runtime/`）、Java 25（`jdk-25/`）、Tunnel トークン（`secrets/`）、状態ファイル（`state/`）、ログ（`logs/`）、バックアップ（`backups/`）を分離して配置します。
- **Muse Secure VM ネットワーク適合（正規プロキシ経由）**
  `config/relays.conf` 定義に基づく `socat` ローカル TCP リレー 6 本（Mojang 認証・Discovery 系 4 本 + Cloudflare Edge 2 本）、`runtime-hosts` の `unshare --mount` バインド、`truststore-jdk25.jks`（JDK 25 `cacerts` + システム/プロキシ CA）、および Java 起動時のプロキシ環境変数除外を組み合わせて、`online-mode=true` と Cloudflare Named Tunnel を両立しています。
- **軽量・高速起動（12〜16 秒復旧 / RSS ~450–650 MiB）**
  Fabric 26.3 + 最適化 Mod 5 種（Lithium / FerriteCore / Krypton / ServerCore / Fabric API）、`-XX:+UseSerialGC`、`-XX:TieredStopAtLevel=1`、`-XX:+UseCompactObjectHeaders`、Leyden AOT キャッシュ（`app.aot`、未生成/破損時は自動フォールバック）を採用しています。
- **堅牢な自動復旧（5 秒ポーリング）**
  `flock` 多重起動防止、`boot_id` 変化検知（リセット時の誤 WAKE 防止）、並列起動、30 分ごとのワールド自動バックアップ（`save-off` / `save-all flush` / `save-on` trap 保証、6 世代保持）を備えています。
- **読み取り専用の安全設計 AI コンパニオン**
  `!muse <質問>`（クールダウン・許可リスト対応）および 15 分ごとの在籍時ダイジェストで、26.3 ワールド形式（`world/players/stats/`・`world/players/data/`）を標準ライブラリのみで解析し、`tellraw @a` 経由（JSON エスケープ・200 文字制限）で返答します。

---

## ディレクトリ構成

```text
.
├── README.md                  # 本ドキュメント（人間向けガイド）
├── AGENTS.md                  # Muse 向けステップバイステップ構築指示書
├── LICENSE                    # MIT License
├── versions.env               # Minecraft / Fabric / JDK 25 / Mod / cloudflared バージョン定義
├── install.sh                 # 冪等セットアップスクリプト（--skip-aot, --update-mods 等対応）
├── config/
│   ├── config.env.example     # 環境設定テンプレート（パス・JVM・AI・間隔設定）
│   ├── server.properties.tmpl # server.properties テンプレート
│   └── relays.conf            # ローカル TCP リレー 6 本の定義
├── bin/
│   ├── common.sh              # パス解決・設定読み込み・JVM オプション生成等の共通関数
│   ├── ensure-up.sh           # 自動復旧本体（リレー・cloudflared・Fabric・バックアップ）
│   ├── ai-companion.sh        # !muse チャット監視 & 定時ダイジェスト
│   ├── inspect-player.py      # 26.3 対応・標準ライブラリ完結 NBT / 統計パーサー
│   ├── send-tellraw.sh        # JSON エスケープ & 200 文字制限付きゲーム内発言ヘルパー
│   ├── build-truststore.sh    # JDK 25 cacerts + システム/プロキシ CA から JKS 生成
│   └── build-aot.sh           # app.aot 生成（Java 25 1-step / 2-step フォールバック対応）
├── hooks/
│   ├── mc-ensure-up.sh        # Muse フック用ラッパー（復旧）
│   └── mc-ai-companion.sh     # Muse フック用ラッパー（AI コンパニオン）
├── skill/
│   └── SKILL.md               # Muse カスタムスキル定義
└── experiments/               # （任意・本体から分離）VM 寿命計測用スクリプト
```

Muse VM 上の配置レイアウト（デフォルト `MC_BASE_DIR=/home/hatch/pdata/mc-fabric`）：

```text
/home/hatch/pdata/mc-fabric/
├── repo/       # 本リポジトリ (git clone)
├── runtime/    # server.jar, fabric-libs/, mods/, world/, app.aot, truststore-jdk25.jks, cloudflared-bin
├── jdk-25/     # Temurin JDK 25
├── secrets/    # cloudflared.token (chmod 600)
├── state/      # DISABLED, AI_DISABLED, boot_id, runtime-hosts, stats-baseline-*.json
├── logs/       # ensure-up.log, server.log, socat.log, cloudflared.log, vm-resets.log, wakes.log
└── backups/    # world-YYYYMMDD-HHMMSS.tar.gz (最大6世代)
```

---

## 人間側の事前準備（Cloudflare Tunnel）

Muse Secure VM には外部からのインバウンド到達手段がないため、**Cloudflare Zero Trust Named Tunnel** を使用します（Quick Tunnel `trycloudflare.com` は 403、playit.gg は傍受 CA・UDP 制御チャネル非対応のため利用不可）。

1. Cloudflare ダッシュボードに独自ドメイン（例: `mc.example.com`）を追加しておく。
2. **Zero Trust → Networks → Tunnels** で新しい Tunnel（Cloudflared）を作成する。
3. **Public Hostname** に以下を設定する：
   - Subdomain / Domain: 任意の接続用ホスト名（例: `mc.example.com`）
   - Service Type: **`TCP`**
   - URL: **`127.0.0.1:25565`**
4. 発行された **Tunnel Token**（`eyJ...` で始まる長い文字列）を控える。
   - **注意**: トークンを直接 Git リポジトリにコミットしないでください。

---

## Muse へ投げる一発プロンプト

事前準備ができたら、Muse のチャットへ以下のように指示します：

```text
この GitHub リポジトリ（https://github.com/<your-org>/<your-repo>）の `AGENTS.md` を読んで、Minecraft 26.3 (Fabric) サーバーをセットアップしてください。
Cloudflare Tunnel トークンは後続メッセージ（または安全な入力手順）で渡します。初期ホワイトリストに追加したい MCID は `<YourMCID>`、AI コンパニオン（!muse・時報）は有効（許可リストは `*`）でお願いします。
```

---

## クライアント側の接続手順（Modflared）

Cloudflare Tunnel で公開した TCP サービス（HTTP/2 経由）へ Minecraft クライアントから接続するには、クライアント側に **[Modflared](https://modrinth.com/mod/modflared)** を導入するのが最も手軽です。

1. クライアントに **Minecraft 26.3 + Fabric Loader**（および必要に応じて Fabric API）を導入する。
2. **Modflared** の 26.3 対応版 JAR をクライアントの `mods/` フォルダへ入れる。
3. Minecraft のマルチプレイ画面から、サーバーアドレスに Cloudflare で設定したホスト名（例: `mc.example.com`）を入力して接続する。

（Modflared を使わずに接続したい場合は、PC 側で `cloudflared access tcp --hostname mc.example.com --listener 127.0.0.1:25565` を起動し、ゲーム内から `127.0.0.1:25565` へ接続してください。）

---

## 既知の制約と挙動（Muse Secure VM）

実機検証で確認されたプラットフォーム特有の制約です：

1. **予告なしの VM 差し替え（リセット）**
   - Muse Secure VM は予告なく再起動・差し替えが発生する場合があります（`/home/hatch` 配下のファイル、フック定義、スキルは永続化されますが、稼働中プロセスと `/tmp`・`/etc` 変更はリセットされます）。
   - `mc-ensure-up`（5 秒ポーリング）が `boot_id` の変化を検知し、リレー・`cloudflared`・Fabric を並列起動するため、**検知から約 20 秒で `Done` まで自動復旧**します（プレイヤー視点の切断時間は約 40〜60 秒）。
2. **リセット直後の「You logged in from another location」**
   - VM 強制差し替えの直後に素早く再接続すると、旧セッションのタイムアウト前に再ログイン判定となりバニラ標準の重複ログインキックが出ることがあります。10〜20 秒ほど待つかクライアントを再起動してから再接続してください。
3. **共有 CPU / メモリ制約**
   - 割り当てリソースが限られるため（共有 vCPU / 共有メモリ）、`config.env` のデフォルトでは `-Xms256M -Xmx512M`、`view-distance=8`、`simulation-distance=6`、`max-players=5` に調整されています。
4. **Minecraft 26.3 特有の仕様**
   - `spawnChunkRadius` ゲームルールは廃止され、ゲームルール名は `snake_case` になっています。
   - サーバーコンソールでの `say` コマンドがエラーになるため、ゲーム内告知は `bin/send-tellraw.sh` を使用してください。
   - プレイヤー統計・NBT は `world/players/stats/<UUID>.json` および `world/players/data/<UUID>.dat` に保存されます。

---

## 手動操作・カスタマイズ

### `install.sh` オプション

```bash
./install.sh --accept-eula       # 初回フルセットアップ（EULA 同意）
./install.sh --skip-aot          # AOT キャッシュ生成をスキップ
./install.sh --only-aot          # Mod や JVM 設定変更後に app.aot だけ再生成
./install.sh --only-truststore   # CA 証明書更新後に truststore-jdk25.jks だけ再生成
./install.sh --update-mods       # versions.env に従い Modrinth から最新互換版へ更新
./install.sh --force-config      # server.properties をテンプレートから再生成
```

### サーバー停止・AI 一時停止

- **サーバー全体を一時停止**（自動復旧を止めてから安全停止）：
  ```bash
  touch /home/hatch/pdata/mc-fabric/state/DISABLED
  tmux send-keys -t mc-fabric 'save-all flush' Enter
  sleep 2
  tmux send-keys -t mc-fabric 'stop' Enter
  ```
- **AI コンパニオンのみ停止**（ゲームサーバーは稼働したまま `!muse` と時報を止める）：
  ```bash
  touch /home/hatch/pdata/mc-fabric/state/AI_DISABLED
  ```

---

## ライセンス

[MIT License](LICENSE)
