---
doc-provenance:
  layer-1-format: 1.0.0
  layer-2-template: 1.3.0
  rendered: 2026-12-08
---
# ISO-to-EC2 AMI Builder

> [英語版](README.md)も参照できます。

## 免責事項

**利用は自己責任です。** 本成果物はユーザーの指示に基づき、OpenAI Codex が生成しました。アサーション、ヒアドキュメント、コマンドモックのテスト補助ファイルは、Claude が作成した Bash RHEL コンテナ試験プロジェクトから移植しています。実行前にコードを確認してください。ソフトウェアは一切の保証なしに現状のまま提供されます。適用される法令や規約の順守、OS コンポーネントの再配布権、AWS の料金、テスト用リソースの削除は利用者の責任です。[リポジトリの免責事項](https://github.com/usui-tk/ai-generated-artifacts/blob/main/README.ja.md)

## ライセンス

本プロジェクトにはリポジトリの MIT ライセンスが適用されます。再配布時は著作権表示とライセンス表示を残してください。第三者の OS、パッケージ、署名鍵にはそれぞれの条件が適用されます。[LICENSE](https://github.com/usui-tk/ai-generated-artifacts/blob/main/LICENSE)

## なぜこれが必要か

Nested KVM が利用できるホストで、OS インストールメディアから x86_64 の非公開 Amazon EC2 AMI を作成します。共通の Bash スクリプトが入力の検証、QEMU の実行、ゲスト起動結果の検証、stream-optimized VMDK への出力、AWS VM Import/Export と EC2 を使った登録を行います。ホストとゲストのプロファイルで、必要な RPM、起動方式、Kickstart、ゲストの準備手順を定義します。

### 適している用途

- Oracle Linux 10、Azure Linux 4.0、Photon OS 5.0 のイメージを作成し、AWS CLI v2、ENA、SSM Agent の導入資材を評価する。
- x86_64 向けの共通処理に、動作確認した Linux インストーラーのプロファイルを追加する。

### 対象外

無人 ISO ビルド用に Oracle Linux 10、Azure Linux 4.0、Photon OS 5.0 のプロファイルがあります。ほかのメディアでは対応するプロファイルを用意するか、検証済みの入力で汎用の対話型プロファイルを使います。Photon OS 5.0 には、固定した公式 AWS 向け RAW アーカイブ専用のローカルディスク準備ツールがあります。EC2 での運用適格性確認や AMI の一般公開には別途受入確認が必要です。

### 読者向けナビゲーション

- [SPEC.md](SPEC.md) に動作仕様とリポジトリへの受け入れ状態を記載しています。
- [TESTING.md](TESTING.md) にローカルテスト、OCI マトリクス、EC2 受入確認を記載しています。
- [リリースレビューチェックリスト（英語）](review-checklist.md) に候補版の確認手順と結果記録のひな形を記載しています。
- [CHANGELOG.md](CHANGELOG.md) にバージョンごとの変更を記載しています。
- [リポジトリのエージェント向けガイド](https://github.com/usui-tk/ai-generated-artifacts/blob/main/AGENTS.md) に共通規約と変更手順を記載しています。

## フォルダ構成

| パス | 内容 |
| --- | --- |
| `build-iso-to-ec2-ami.sh` | メインの Bash スクリプト |
| `tools/setup-build-host.sh` | 選択したビルドホストの準備内容を確認して適用 |
| `lib/`、`guest/`、`tools/` | ホスト、ディスク、AWS、ゲストに共通の処理 |
| `profiles/` | `amazon-linux-2023/`、`amazon-linux-2027/`、`azure-linux-4.0/`、`oracle-linux-10/`、`photon-os-5.0/` など、OS とバージョンが同じ階層に並ぶ |
| `config/` | 設定例、VM Import 用 IAM テンプレート、AWS CLI 共通のバージョン固定情報 |
| `tests/` | 共通ランナー、スコープ別プレフィックス付きの Bats ケース・起動スクリプト・補助ツール、OCI イメージ定義、コミット対象のフィクスチャ |
| `README.md`、`README.ja.md`、`SPEC.md`、`TESTING.md`、`review-checklist.md`、`CHANGELOG.md` | 利用者および保守担当者向け文書 |

インストールメディア、署名済み RPM やダウンロードしたテスト資材、AWS 環境を含む実行設定、出力イメージ、ログ、エビデンスはリポジトリ外の作業フォルダに置いてください。

## クイックスタート

x86_64 のビルドホストに Nested KVM を用意します。ホスト検査は既定で SELinux Enforcing を必須とします。無人ビルドは検証済み ISO で起動し、インストールとゲスト準備の間に公式リポジトリと署名済み資材の配布先へ接続します。Photon の Kickstart は NIC なしで実行し、ゲスト準備中に公式リポジトリへ接続します。Amazon Linux 2023／2027 プレビューの標準 QEMU は `passt` を使います。セットアップツールがプロファイルで指定された前提パッケージを導入します。`host-check` では QEMU と passt が公式リポジトリへの接続に必要な方式を提供するかを確認します。ゲストの名前解決とリポジトリへの接続は、実際のビルドで確認します。AMI 登録用の資格情報、非公開 S3 バケット、VM Import ロールは対象アカウントで用意します。[VM Import](config/vm-import-prerequisites.yaml)・[実行者 IAM、KMS、後片付け](config/aws-caller-policies.md)

### コマンドオプションで 2 段階の AMI を構築する

ホストの準備後、各ホストで `build` を 1 回ずつ実行します。`./build-iso-to-ec2-ami.sh presets` で [ホストとゲストの組み合わせ](config/build-presets.json) を確認できます。JSON の編集や ISO の個別ダウンロードは不要です。両ホストで同じコミットを使い、プロジェクトディレクトリから実行します。アカウント、リージョン、バケット、親 AMI ID は実値に置き換えます。リポジトリ外にビルドユーザー所有の専用作業領域を用意してください。登録には費用がかかります。両ホストのロールには [登録用と EC2 参照用の権限](config/aws-caller-policies.md) が必要です。

両プリセットの既定は Enforcing です。以下の第 1 試験は、許可された Permissive の非公開試験です。第 1 ホストが Enforcing の場合はセットアップ、ホスト検査、ビルドから `--allow-selinux-permissive` を外します。`al2023-ol10` でこのオプションを付けても Enforcing のまま実行できます。実行結果の `ec2_host.selinux_mode` と `selinux.permissive_used` を確認し、モードや指定を変える場合は実行 ID を新しくします。第 2 プリセットは Enforcing 専用です。

起動引数に `selinux=0` または `enforcing=0` があると、通常の `host-check` でも停止します。セットアップの `aws_cli.rpm_upgrade_requested`、初回の KVM 検査結果と標準エラーを記録します。ホストプロファイルによる警告は動作判定と別に確認します。Oracle Linux 10 では `nested-kvm-not-supported-by-oracle`、RHEL 10 では `aws-l0-not-tested-by-red-hat` が表示されます。

**1. Amazon Linux 2023 → Oracle Linux 10.3**　ビルドに使うローカルユーザーを指定し、1 行ずつ実行します。計画では変更しません。適用時に、指定ユーザーの権限で EC2 の設定確認と一時 VM の起動試験を実施します。`nested_kvm.provisioning.relogin_required` が `true` なら、3 行目の前に再ログインします。

第 1 ホストで適用前に `rpm -q coreutils coreutils-single` を 1 回実行し、両方の表示と終了値、適用時の標準エラーを保存します。片方が未導入でも照会は非 0 になり得ます。jq の追加前に計画を実行します。このプロファイルでは導入済みの `coreutils-single` が 8 コマンドを提供し、すべて実行できる場合に利用します。適用後に `coreutils_provider` を確認します。強制的なパッケージの入替えは行いません。

両ホストとも、新しいホストイメージまたは管理者が承認した新しいリポジトリを使います。`--kvm-user` 付きの適用時には、アップロード用 CLI で S3 の 10 操作をオフライン検査します。EC2 照会用の補助 CLI で S3 の機能不足は補えません。Nested KVM 検査では QEMU の PCI NVMe 対応も調べます。`qemu-nvme-model-unavailable` が出たホストでは停止し、QEMU パッケージを確認します。KVM とファームウェアの実動作検査は引き続き必須です。

```bash
./tools/setup-build-host.sh --host-profile amazon-linux/2023 --plan --allow-selinux-permissive --kvm-user ec2-user
sudo ./tools/setup-build-host.sh --host-profile amazon-linux/2023 --apply --allow-selinux-permissive --kvm-user ec2-user
./build-iso-to-ec2-ami.sh host-check --host-profile amazon-linux/2023 --allow-selinux-permissive --verify-nested-kvm
```

適用結果は `status: ready` と `nested_kvm.assessment.passed: true`、一般ユーザーの確認結果は `ready: true` と `nested_kvm.passed: true` を必須とします。第 1 ホストのみ、明示的に許可した Permissive の警告を伴う非公開試験です。Enforcing の正式受入とは別に記録します。[ホスト試験と失敗時の対処](TESTING.md#nested-kvm-host-qualification)

```bash
./build-iso-to-ec2-ami.sh build --preset al2023-ol10 \
  --work-root /data/iso-ami --run-id ol10-uat-01 \
  --account-id 123456789012 --region ap-northeast-1 --bucket REPLACE_BUCKET \
  --allow-selinux-permissive --apply
```

終了値 0、`success: true`、`ami_available: true`、`launch_permissions_verified: true` を確認し、`ami_id` と `run_id` を控えます。その AMI から同一アカウント・リージョンに **新しいビルドホスト** を起動します。UEFI、Nested Virtualization、IMDSv2 必須、ビルド用インスタンスプロファイル、十分なディスクを指定します。元のディスクは 16 GiB です。ルート拡張後の空き容量を確認するか、専用データ領域を用意し、`cloud-user` で接続してください。ホストの起動は管理者の作業です。smoke 用インスタンスは流用しません。

**2. 上記の Oracle Linux ホスト → Azure Linux 4.0**　初回起動処理が完了したら、Enforcing のまま次を順に実行します。グループ変更後は 3 行目の前に再ログインしてください。

第 2 ホストで初期化後に `cloud-init status --long` を 1 回保存します。処理の完了と EC2 データソースの使用を別々に確認します。

```bash
./tools/setup-build-host.sh --host-profile oracle-linux/10 --plan --kvm-user cloud-user --verify-default-kernel
sudo ./tools/setup-build-host.sh --host-profile oracle-linux/10 --apply --kvm-user cloud-user --verify-default-kernel
./build-iso-to-ec2-ami.sh host-check --host-profile oracle-linux/10 --verify-nested-kvm
```

第 1 試験と同じ KVM 合格条件に加え、適用結果の `default_kernel_verified: true` を確認します。Oracle のサポート対象外を示す警告は動作合格時も残ります。動作試験が失敗または未実施の場合はここで停止します。ビルド開始時に親 AMI と実行 ID を照合し、Azure の ISO を取得します。

```bash
./build-iso-to-ec2-ami.sh build --preset ol10-azure4 \
  --work-root /data/iso-ami --run-id az4-uat-01 \
  --account-id 123456789012 --region ap-northeast-1 --bucket REPLACE_BUCKET \
  --parent-ami-id ami-REPLACE_FROM_STAGE_1 --parent-run-id ol10-uat-01 \
  --apply
```

第 1 試験と同じ成功項目に加え `ec2_host.parent_verified: true` を確認します。保存結果を再表示するには `./build-iso-to-ec2-ami.sh status --config /data/iso-ami/az4-uat-01.json` を実行します。`last_result` は記録した操作の結果です。検証済みの中間状態から再試行するときは同じ引数を使い、[リソース照合](config/aws-caller-policies.md) が済むまで両ホストの作業領域を保持してください。SSM 実機確認も行う場合は [TESTING.md](TESTING.md#two-stage-user-acceptance) の smoke オプションを **初回ビルド時に** 追加します。通常のビルドでは検証用 EC2 は起動しません。

### 設定ファイルを使うビルド

`host_profile` は実際のホストに合わせ、新しい `run_id` を割り当て、`iso.path` に取得した ISO を指定します。各設定例の `profile` がゲスト OS を選択します。`iso.path` や `work_root` の相対パスは、設定ファイルの場所を基準に解決します。AMI を登録する場合は `aws.account_id` と `aws.bucket` の仮値を置き換え、対象アカウントに合わせて `aws.region` と `aws.role_name` を設定します。以下のプロジェクトコマンドは、プロジェクトディレクトリから実行します。

無人ビルドで ENA を既定でビルドし、SSM Agent、AWS CLI v2、`ttyS0` のシリアルコンソールを設定します。ゲストの AWS CLI v2 は公式 OS リポジトリの RPM を優先します。照会に成功し、利用可能な v2 RPM がない場合に限り AWS の署名付き ZIP を使います。`fetch-iso.sh` は利用可能な承認済み Metalink を優先し、利用できない場合は検証済みの公式 URL を使います。[仕様](SPEC.md#b8-automated-build)

無人インストールでは SSM Agent 3.3.5828.0 の固定版 x86_64 RPM と分離署名を使います。Oracle Linux 10 は既存の暗号ポリシーの下で分離署名と RPM ダイジェストを検証し、Azure Linux と Photon は RPM 内蔵署名も検証します。AWS が公開する Systems Manager のサポート対象は、Oracle Linux では 9.x までで、Azure Linux と Photon OS は掲載されていません。3 プロファイルとも、本ツールのローカル試験でパッケージ導入を、対象アカウントのスモーク試験でエージェントの稼働とマネージドノードの通信を検証します。[AWS の対応 OS](https://docs.aws.amazon.com/systems-manager/latest/userguide/operating-systems-and-machine-types.html)

ベンダーの公式 OCI ベースイメージは、ベンダー自身が選んだ最小限のユーザーランドです。ダイジェストで固定した RPM 台帳を、VM に必要な最小パッケージ集合を選ぶ基準にします。各プロファイルで起動とクラウド対応に必要なパッケージを追加し、コンテナ固有のパッケージは必要に応じて VM 用に対応付けます。承認済みリポジトリから名前とアーキテクチャで解決し、解決時と導入後の NEVRA を記録します。[OCI を基準とする RPM 導入](SPEC.md#b11-oci-based-rpm-provisioning)

### EC2 ビルドホストの準備

利用するリージョンで、`nested-virtualization` を備えた x86_64 のインスタンスタイプを選びます。AWS の対応ファミリーには M7i、M8i、C7i、C8i、R8i、I7i などがあります。`aws_region` を設定し、インスタンスタイプの参照権限を持つ端末で照会します。

```bash
aws ec2 describe-instance-types --region "$aws_region" \
  --filters Name=processor-info.supported-features,Values=nested-virtualization \
  --query 'InstanceTypes[].InstanceType' --output table
```

新規インスタンスでは、起動時に **高度な詳細** の **ネストされた仮想化** を有効にします。EC2 CLI の起動オプションは `--cpu-options NestedVirtualization=enabled` です。既存インスタンスは停止し、**アクション > インスタンスの設定 > CPU オプションの変更** で有効化してから起動します。CLI で変更する場合は、意図したコア数とコアあたりのスレッド数を維持して `modify-instance-cpu-options` の `--nested-virtualization enabled` を使います。[EC2 のネストされた仮想化](https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/amazon-ec2-nested-virtualization.html)

セットアップは、選択したプロファイルの RPM を導入します。AWS CLI v2 は OS リポジトリの RPM を優先し、照会で対象 RPM が見つからずプロファイルが許可する場合は、固定版の署名付きインストーラーを使います。実際のホスト OS と SELinux モードに合わせて手順を選びます。[ビルドホストの仕様](SPEC.md#b2-inputs)

#### Amazon Linux 2023（SELinux Permissive）

Amazon Linux 2023 は既定で SELinux が有効な Permissive で起動します。`getenforce` で現在のモードを確認します。現在 Permissive のホストで明示的に許可された診断を行う場合は、セットアップの計画・適用とホスト検査に例外を指定します。`host-check` はビルドを実行するユーザーで実行します。[Amazon Linux 2023 の SELinux 既定値](https://docs.aws.amazon.com/linux/al2023/ug/default-SELinux-modes-states.html)

```bash
getenforce
./tools/setup-build-host.sh --host-profile amazon-linux/2023 --plan --allow-selinux-permissive
sudo ./tools/setup-build-host.sh --host-profile amazon-linux/2023 --apply --allow-selinux-permissive
./build-iso-to-ec2-ami.sh host-check --host-profile amazon-linux/2023 --allow-selinux-permissive
```

診断用のセットアップは、現在の SELinux 設定のまま必要なパッケージを導入します。例外を使ったセットアップは `selinux.reboot_required: false` を返します。セットアップと `host-check` は標準エラーに警告を出し、JSON に `selinux.permissive_used: true` と `selinux-permissive-allowed` を記録します。ビルド前に `host-check` の `ready: true` を確認します。

ゲストのビルド設定例をコピーし、次の項目をトップレベルに指定します。例外を使った記録は `host-evidence.json` の `selinux.permissive_used_in_run: true` に残ります。同じ run の後続操作を Enforcing で実行した場合も、この記録を引き継ぎます。

```json
{
  "host_profile": "amazon-linux/2023",
  "allow_selinux_permissive": true
}
```

後述の [Oracle Linux 10](#oracle-linux-10) と [Azure Linux 4.0](#azure-linux-40) の手順で、両方の公式 ISO を取得・検証します。チェックアウト外の下記ディレクトリに設定を `oracle-diagnostic.json` と `azure-diagnostic.json` として保存します。それぞれに `iso.path` と、ゲストごとに新しい固有の `run_id` を指定します。Oracle の VMDK 出力が成功してから Azure のビルドを開始します。

```bash
run_dir="$HOME/iso-to-ec2-ami-work"
./build-iso-to-ec2-ami.sh build --config "$run_dir/oracle-diagnostic.json" --apply --build-only &&
  ./build-iso-to-ec2-ami.sh build --config "$run_dir/azure-diagnostic.json" --apply --build-only
```

診断は検証済み VMDK の出力で終了し、AWS への公開処理は行いません。正式な受入は Enforcing のホストで、新しい run ID を使ってビルドから実施します。上記の 2 段階の非公開試験は別枠で扱います。

Amazon Linux 2023 で正式なホスト受入を行う場合は、通常のセットアップで Enforcing を設定します。ビルド設定では `host_profile` に `amazon-linux/2023` を指定し、`allow_selinux_permissive` は `false` を指定するか省略します。適用後に `selinux.reboot_required: true` が表示されたら、`sudo reboot` を実行して再接続します。Enforcing が有効になったら、ビルドを実行するユーザーで `host-check` を実行します。[Enforcing への変更](https://docs.aws.amazon.com/linux/al2023/ug/enforcing-mode.html)

```bash
./tools/setup-build-host.sh --host-profile amazon-linux/2023 --plan
sudo ./tools/setup-build-host.sh --host-profile amazon-linux/2023 --apply
```

```bash
getenforce
./build-iso-to-ec2-ami.sh host-check --host-profile amazon-linux/2023
```

#### RHEL 10 系（SELinux Enforcing）

RHEL 10 の既定は Enforcing です。ビルドホストで `getenforce` を実行して Enforcing を確認し、実際のディストリビューションに合うプロファイルを指定します。[RHEL 10 の SELinux モード](https://docs.redhat.com/ja/documentation/red_hat_enterprise_linux/10/html/using_selinux/changing-selinux-states-and-modes)

| ビルドホスト | プロファイル ID |
| --- | --- |
| Red Hat Enterprise Linux 10 | `rhel/10` |
| AlmaLinux 10 | `almalinux/10` |
| Rocky Linux 10 | `rocky/10` |
| Oracle Linux 10 | `oracle-linux/10` |

```bash
host_profile=rhel/10
getenforce
./tools/setup-build-host.sh --host-profile "$host_profile" --plan
sudo ./tools/setup-build-host.sh --host-profile "$host_profile" --apply
```

現在のモードと起動時の設定が Enforcing のホストでは、`selinux.reboot_required: false` が返ります。セットアップが `true` を返した場合は再起動して再接続します。ビルドを実行するユーザーでホストを検査し、`ready: true`、`selinux.mode: "Enforcing"`、`selinux.permissive_used: false` を確認します。ISO を使う前に、KVM、ファームウェア、ネットワーク方式も確認します。

```bash
host_profile=rhel/10
./build-iso-to-ec2-ami.sh host-check --host-profile "$host_profile"
```

ゲストのビルド設定例をコピーし、次の項目をトップレベルに指定します。`host_profile` は実際のホストに合わせます。`allow_selinux_permissive` を省略した場合も既定の Enforcing 要件が適用されます。

```json
{
  "host_profile": "rhel/10",
  "allow_selinux_permissive": false
}
```

どちらのホストでも、正式な EC2 受入では新しい run ごとに `host-evidence.json` の `selinux.permissive_used_in_run: false` とゲストの SELinux 要件を確認します。[実環境受入](TESTING.md#ec2-acceptance)

### Oracle Linux 10

公式 Oracle Linux 10.3 x86_64 フルDVDを使います。公式の BaseOS Latest、AppStream、UEKR8 を使用し、取得時点の最新 UEK 8 と同じ版の開発 RPM を選びます。その UEK を UEFI の既定起動先に設定し、ENA を Kbuild します。EC2 の初回ログインでは `cloud-user` とインスタンスの SSH 鍵を使います。Oracle と Photon では、カーネルを変更するときに ENA と対応する initramfs の再ビルドが必要です。この例は VMDK の出力まで実行します。`--build-only` はホストの AWS CLI、アカウント設定、発行 API を省略します。ゲストはインストールと準備に必要な OS と AWS 資材の公式配布先に接続します。

```bash
run_dir="$HOME/iso-to-ec2-ami-work"
mkdir -p "$run_dir/media"
cp config/oracle-linux-10-build.example.json "$run_dir/oracle-build.json"
tools/fetch-iso.sh --profile oracle-linux/10 \
  --output "$run_dir/media/OracleLinux-R10-U3-x86_64-dvd.iso"
vi "$run_dir/oracle-build.json"
./build-iso-to-ec2-ami.sh build --config "$run_dir/oracle-build.json" --apply --build-only
```

AMI まで一括作成するには、AWS 設定を入力して `--build-only` を外します。出力済みの検証済み VMDK を登録する場合は、AWS 設定を追加し、実行 ID とローカルのビルド入力を維持して `publish --config FILE --apply` を実行します。公式 DVD から EC2 起動までの受入条件と、Oracle Linux 10.3 の媒体・リリースの検査は試験資料を参照してください。[Oracle Linux 10 UEFI acceptance](TESTING.md#oracle-linux-10-uefi-acceptance)

### Azure Linux 4.0

公式の Microsoft x86_64 ISO を使用します。Microsoft の本番リポジトリを利用してパッケージを更新し、実行カーネルと同じ版の開発 RPM を選んで ENA を DKMS でビルドします。この例は上記の AWS 設定で非公開 AMI を登録します。VMDK の出力まで実行する場合は `--build-only` を追加します。

```bash
run_dir="$HOME/iso-to-ec2-ami-work"
mkdir -p "$run_dir/media"
cp config/azure-linux-4-build.example.json "$run_dir/build.json"
tools/fetch-iso.sh --profile azure-linux/4.0 \
  --output "$run_dir/media/AzureLinux-4-x86_64.iso"
vi "$run_dir/build.json"
./build-iso-to-ec2-ami.sh build --config "$run_dir/build.json" --apply
```

Microsoft の Azure Linux サポートは Azure 上の用途を対象としています。この EC2 プロファイルはワークロードの評価用です。対象アカウントで受入手順を実行してください。[Azure Linux のサポート範囲](https://learn.microsoft.com/en-us/azure/azure-linux/report-issues-request-features)

EC2 では、Azure の cloud-init パッケージが SSH ユーザーに `azureuser` を選びます。インスタンスに設定した EC2 の SSH 公開鍵を使います。

ホストと入力の検査、OS インストール、ゲストの設定、NVMe を使った検証用の起動、VMDK の出力、非公開 AMI の登録まで自動で実行します。AMI が利用可能になると結果を JSON で出力します。AWS の処理では料金が発生する場合があります。EC2 で受入検証をする場合は `aws.smoke.ssm.instance_profile_arn` を含む `aws.smoke` を設定し、AMI の登録後に `smoke --config FILE --apply` を実行します。[AWS 設定例](config/aws.example.json)

### Photon OS 5.0

設定例で `photon-os/5.0` を選びます。公式 GA Minimal x86_64 ISO が既定です。UEFI で Photon Kickstart をオフライン実行します。次の起動時に、TDNF が公式 release／updates リポジトリから同じ版の `linux` と `linux-devel`、および承認済み OCI 台帳に基づく 38 件の RPM を導入します。ゲスト準備では、そのカーネル向けに Kbuild で ENA をビルドし、GRUB と NVMe 対応の initramfs を構成して、AWS ツールを導入します。`--build-only` は封印済み VMDK の出力で停止します。非公開 AMI を登録する場合は、AWS 設定を入力して `--build-only` を外すか、VMDK 出力後に同じ実行 ID で `publish --config FILE --apply` を実行します。[Photon 設定例](config/photon-5-build.example.json)・[Photon ISO の受入](TESTING.md#photon-os-50-iso-acceptance)

```bash
run_dir="$HOME/iso-to-ec2-ami-work"
mkdir -p "$run_dir/media"
cp config/photon-5-build.example.json "$run_dir/photon-build.json"
tools/fetch-iso.sh --profile photon-os/5.0 \
  --output "$run_dir/media/photon-minimal-5.0-dde71ec57.x86_64.iso"
vi "$run_dir/photon-build.json"
./build-iso-to-ec2-ami.sh build --config "$run_dir/photon-build.json" --apply --build-only
```

Photon プロファイルは EC2 の SSH ユーザーを `photon` に設定します。インスタンスに設定した EC2 の SSH 公開鍵を使います。

公式 GA Full x86_64 ISO を使う場合は、取得コマンドに `--variant full` を追加し、`iso.path` をそのファイルに変更して `iso.sha256` に `98857f075c0d1bbb778a9a7ba1677a167b4340b0583793a3958bc938f968d0b5` を指定します。どちらも配布元の公開 SHA-512、正確なファイルサイズ、プロファイルに固定した SHA-256 を照合します。`--check-source` は Photon プロファイルの固定値を表示します。ISO 本体の検証には `--output FILE` を使います。Photon は AWS VM Import/Export と Systems Manager の対応 OS 表に掲載されていません。登録、Nitro、SSM は対象アカウントで受入確認します。[Photon 公式配布](https://github.com/vmware/photon/wiki/Downloading-Photon-OS#photon-os-50-ga-binaries)・[AWS インポート要件](https://docs.aws.amazon.com/vm-import/latest/userguide/prerequisites.html)・[SSM 対応 OS](https://docs.aws.amazon.com/systems-manager/latest/userguide/operating-systems-and-machine-types.html)

### Photon OS 5.0 のディスク診断

Photon OS 5.0 GA x86_64 の公式 Amazon イメージアーカイブを下記の作業ディレクトリにダウンロードします。ツールはアーカイブ全体の SHA-512 を照合し、指定された 8 GiB の RAW メンバーを取り出します。作成した QCOW2 と出所の記録は新規ディレクトリに保存します。この QCOW2 はローカル起動の調査に使います。EC2 発行工程の入力は、ISO ビルド工程で封印した VMDK です。[Photon OS のダウンロード](https://github.com/vmware/photon/wiki/Downloading-Photon-OS#photon-os-50-ga-binaries)・[ディスク診断と受入](TESTING.md#photon-os-50-disk-diagnostic)

```bash
disk_dir="$HOME/iso-to-ec2-ami-work/photon"
mkdir -p "$disk_dir"
tools/prepare-disk-input.sh --profile photon-os/5.0 \
  --source "$disk_dir/photon-ami-5.0-dde71ec57.x86_64.tar.gz" \
  --out "$disk_dir/uefi-probe"
```

### 復旧と個別の操作

状態を更新するコマンドは事前検査とロック取得の後、実行ディレクトリに非公開の標準エラーログを保存します。インストールと検証のシリアルログは個別に記録します。記録は作業ディレクトリで確認し、抜粋を共有するときは機密情報を除去してください。

同じ設定で `plan` を実行すると ISO とホストを検査できます。`status` では保存済みの実行状態と自動処理の進行状況を参照できます。確認済みの地点から再試行する場合は、同じ設定と実行 ID で `build` を再実行します。インストールやゲスト準備が完了確認前に中断された場合は、調査のために元の実行ディレクトリを保存し、新しい実行 ID を使います。手動プロファイルでは、アクション一覧の個別コマンドを使えます。[再試行の仕様](SPEC.md#b8-automated-build)・[Azure の個別操作](SPEC.md#b6-azure-linux-guest-preparation-and-operations)・[実行者 IAM、KMS、後片付け](config/aws-caller-policies.md)

## CI ステータス

| 段階 | 実行方法 | 検証範囲 |
| --- | --- | --- |
| ローカルの構文、静的解析、CLI、回帰検証 | `bash tests/run-all.sh` | Bats の CLI 契約テストと既存のオフライン回帰テストを AWS アカウントの設定なしで実行 |
| コンテナでの署名済み資材の検証 | `bash tests/oci-run-container.sh --list` | 固定資材のケース一覧。試験実行には前提を満たす SELinux Enforcing ホスト、フィクスチャ、出力先が必要 |
| 公式ゲストコンテナ | `bash tests/oci-run-guest.sh --list` | Oracle／Azure のテスト行列。Photon の公式 OCI ユーザーランドでの確認結果は試験資料を参照。[コンテナ検証](TESTING.md#official-guest-container-qualification) |
| イメージとゲストの適格性確認 | EC2 ビルドおよびスモークテスト手順 | AWS で明示的に実行し、エビデンスは外部に保存 |

本プロジェクトはリポジトリの sandbox 段階にあります。バージョン 0.18.3 は GNU stat 8.32 への対応を引き継ぎ、jq 1.8 での登録時の照合、Azure Linux の署名済み ISO の固定値と VM 向けパッケージ選択を修正しました。Nested KVM と AWS の実環境受入は、対象コミット SHA を記録した証跡で確認します。[検証状況](TESTING.md#verification-status-summary)

## ChatGPT Work と QEMU による検証

ChatGPT Work の Linux 実行環境で QEMU を利用できる場合、ChatGPT は仮想マシンを起動してシリアルログと終了コードを確認し、スクリプトやプロファイル資材を修正して該当工程を再実行できます。QEMU の実行ファイルと、必要な実行時間、メモリ、作業容量を確保します。インストール試験には、互換性のあるファームウェアと検証済みの ISO・ゲスト資材も必要です。VM 試験を始める前に、セッションごとの実行条件を確認します。[適用条件と検証範囲](SPEC.md#c3-chatgpt-work-qemu-validation-capability)・[QEMU の事前確認と試験手順](TESTING.md#chatgpt-work-qemu-validation)

2026-12-07（JST）の Azure Linux オフライン診断では、署名済み ISO、NVMe での新規起動、VMDK の内容照合を確認しました。2026-12-08（JST）の公式リポジトリ方式の診断では、ISO のパッケージ処理まで到達しました。公式リポジトリ方式の完走と Oracle フル DVD から導入した UEK の起動は VM 受入で確認します。[Azure Linux の診断](TESTING.md#recorded-azure-linux-40-run)・[Oracle Linux 10 の UEFI 受入](TESTING.md#oracle-linux-10-uefi-acceptance)

2026-12-08（JST）に QEMU 10.0.13 の OVMF／TCG で Photon の Minimal ISO の無人導入を終え、更新前のディスクを NVMe で `ttyS0` のログイン画面まで起動しました。オンラインのゲスト準備試行は公式リポジトリの名前解決で停止しました。[Photon ISO の受入](TESTING.md#photon-os-50-iso-acceptance)・[Photon のディスク診断](TESTING.md#photon-os-50-disk-diagnostic)

この方法でインストーラーやゲスト起動の問題を調べ、新しいディストリビューションのプロファイルを EC2 受入前に検証できます。記録した実行環境には `/dev/kvm` がありませんでした。対応するビルドホストは Nested KVM を使用し、[ホスト準備手順](#ec2-ビルドホストの準備)の SELinux 要件に従います。AWS API の動作はローカルのモックで確認しました。実際の AMI 登録と EC2 起動は [EC2 受入手順](TESTING.md#ec2-acceptance) で検証します。

## アクション一覧

| アクション | 動作 |
| --- | --- |
| `presets`, `build --preset NAME --apply` | 選択肢を表示、または設定作成・ホスト照合・ISO 取得から非公開 AMI 登録まで実行 |
| `build --config FILE --apply` | 設定で選んだ無人ビルドを実行し、非公開 AMI として登録 |
| `build --config FILE --apply --build-only` | 選択した無人ビルドを検証済み VMDK の出力まで実行 |
| `profiles`、`host-profiles`、`--version`、`--help` | プロファイル一覧、バージョン、ヘルプを表示 |
| `tools/setup-build-host.sh --host-profile ID` | `--plan` でホストの準備内容を確認し、`--apply` で適用 |
| `host-plan`、`host-check` | パッケージ配布元の表示、またはローカルホストの要件検査 |
| `plan`、`status`、`challenge` | 入力の検証、実行状態と記録済み AWS リソースの参照、または直近の検証用起動のチャレンジ確認 |
| `install`、`boot`、`guest-kit` | インストーラー起動、ディスクからの起動、またはゲスト準備メディアの作成 |
| `accept-guest`、`export` | 停止ディスクとエビデンスの対応付け、または stream-optimized VMDK の作成 |
| `publish`、`abort-upload`、`smoke` | AMI 登録、実行に紐づく未完了アップロードの中止、またはテストインスタンスの起動 |
| `tools/prepare-disk-input.sh --profile photon-os/5.0 --source FILE --out DIR` | 固定した Photon アーカイブから検証済みのローカル診断用ディスクを作成 |

## フェーズ一覧

| フェーズ | 完了条件 |
| --- | --- |
| 準備 | ホスト、プロファイル、インストール資材とゲスト資材の整合を確認 |
| インストール | インストーラーによる QCOW2 の作成とゲストの準備が完了 |
| 起動確認 | 検証用起動のチャレンジとゲストエビデンスが停止ディスクに対応 |
| エクスポート | VMDK 変換と整合性検証が完了 |
| 発行 | 検証済み S3 オブジェクト、スナップショットの取り込み、非公開 AMI を記録 |
| スモークテスト | EC2 コントロールプレーンの検査と設定済み SSM ゲスト検査が完了 |

## パラメーター

| オプション | 適用範囲 |
| --- | --- |
| `--preset NAME` | `--config` と排他。`--work-root`、`--run-id`、`--account-id`、`--region`、`--bucket` を指定。第 2 試験は `--parent-ami-id` と `--parent-run-id` が必須 |
| `--fetch-iso`、`--smoke` | 設定ファイル方式で ISO を自動取得。プリセットは常に自動取得。`--smoke` は登録後に SSM 検査を追加 |
| `--kvm-user NAME` | ホスト適用時に KVM を準備し、指定ユーザーで実動作と EC2 の状態を検証。`--require-nested-cli` を含む |
| `--verify-nested-kvm` | `host-check` で現在の一般ユーザーによる実動作試験を追加 |
| `--require-nested-cli` | ホストセットアップで EC2 の NestedVirtualization に対応する CLI を確認 |
| `--verify-default-kernel` | ホスト設定適用の前後に、GRUB の既定カーネルと実行中のカーネルを管理者権限で照合 |
| `--config FILE` | ビルド操作。設定内の相対パスは設定ファイルの場所が基準 |
| `--host-profile ID` | ホストセットアップ、`host-plan`、`host-check` で使用。例は `amazon-linux/2023` |
| `--allow-selinux-permissive` | ホストセットアップ（`--plan`、`--apply`）、`host-plan`、`host-check` で使用。`al2023-ol10` では任意、`ol10-azure4` では使用できません。設定ファイル方式では JSON のトップレベルで `allow_selinux_permissive` を指定 |
| `--aws-cli-fixtures DIR` | ホストセットアップの `--apply` で、署名付きインストーラーが必要な場合に固定版の AWS CLI ZIP と分離署名を指定 |
| `--resume` | `install` で既存のインストール先を再開 |
| `--fresh`、`--nvme` | `boot` でメディアなしの起動を検証し、必要に応じて NVMe コントローラーを使用 |
| `--evidence FILE` | `accept-guest` が参照するコンソール出力の JSON |
| `--build-only` | 無人ビルドを VMDK 出力まで実行。ホストの AWS CLI、認証情報、発行 API の呼び出しは不要 |
| `--apply` | `build`、`publish`、`abort-upload`、`smoke` に必須 |

## 設定

`build` には [Oracle Linux 10 設定例](config/oracle-linux-10-build.example.json)、[Azure Linux 4.0 設定例](config/azure-linux-4-build.example.json)、[Photon OS 5.0 設定例](config/photon-5-build.example.json)を使います。個別のコマンドには[手動用の Azure Linux 4.0](config/azure-linux-4.example.json)、[汎用 Linux](config/generic.example.json)、[BIOS プロファイル](config/bios-profile.example.json)の設定例を使います。ホスト ID とゲスト ID は別々に指定します。ホストは Amazon Linux 2023 と 2027 パブリックプレビュー、RHEL 10、AlmaLinux 10、Oracle Linux 10、Rocky Linux 10 のプロファイルを用意しています。ゲストは Oracle Linux 10、Azure Linux 4.0、Photon OS 5.0、および汎用の対話型プロファイルを用意しています。本番運用への適格性は対象のホストとゲストの組み合わせごとに検証します。

QEMU と EC2 の既定の起動方式は UEFI です。BIOS が必須の場合は、ゲストプロファイルで QEMU の BIOS、EC2 の `legacy-bios`、空でない `target.bios_reason` を明示します。実行の各段階で同じ起動方式を維持します。

## 自己検証

プロジェクトフォルダで Bats-core 1.14.0 の固定版キャッシュを用意し、CLI とゲートのテストを実行します。`builder-cli` は CLI 契約7件、`harness-gate` はゲートとレポート検証のシナリオ、`regression` は台帳に登録した回帰ケースを実行します。テストランナーは `PATH` 上の Bats を使用します。ツールは別のコマンドで準備します。

テスト資材のファイル名はスコープと役割で始まります。例として、`aws-test-release.bats` は AWS の発行テスト、`builder-run-cli.sh` はビルダー CLI テストの起動スクリプト、`oci_tool_matrix.py` は OCI テストマトリクスの管理ツールです。ローカルゲートの選択には内容が分かる `--tier` ID を使います。[スコープと役割のプレフィックス](TESTING.md#scope-prefixes-and-file-roles)

```bash
bats_bin=$(python3 tests/harness_setup_bats.py --out "$HOME/.cache/iso-to-ec2-ami")
export PATH="${bats_bin:?Bats setup failed}:$PATH"
bash tests/run-all.sh --list
bash tests/run-all.sh --tier builder-cli --tier harness-gate --require-no-skips
bash tests/oci-run-container.sh --list
```

全階層を検証する場合は、署名済み資材を用意して `bash tests/run-all.sh --require-no-skips` を実行します。TAP、JUnit、標準エラーを保存する場合は、`ISO_AMI_TEST_REPORT_DIR` にチェックアウト外のディレクトリを指定します。レポート照合、フィクスチャ用ツール、検証対象の Python コンポーネントには Python 3 を使用します。旧回帰との対応表、オフライン準備、個別ケースの選択、OCI と EC2 の前提はテストガイドを参照してください。[TESTING.md](TESTING.md)

## トラブルシューティング

| 症状 | 確認事項 |
| --- | --- |
| ホスト検査で要件を満たさない | OS とバージョン、`/dev/kvm` へのアクセス、SELinux Enforcing、プロファイル指定の QEMU、ファームウェア、AWS CLI を確認 |
| AMI 登録前にビルドが停止した | `status` と実行ディレクトリ内のシリアルログを確認。完了確認済みの地点からは同じ設定で再試行。インストールやゲスト準備が完了確認前に中断された場合は新しい実行 ID を使用 |
| 既存の手動インストールを再開できない | その実行を開始した版で再開するか、現行版で新しい実行 ID を使用 |
| ゲストエビデンスが拒否される | 同じ停止ディスクの直近の検証用起動を使用し、正しい nonce と JSON 部分のみを取得 |
| QEMU で起動できるが EC2 のネットワークを利用できない | 起動したカーネルの NVMe ルートと ENA を検証し、設定済みであれば SSM エビデンスを確認 |
| S3 マルチパートアップロードが未完了 | `status` と同じ実行状態を確認し、当該実行に紐づくアップロードを中止する場合は `abort-upload --apply` を使用 |
| 厳格モードで Bats の前提不足によるスキップが出る | `bats --version` が `Bats 1.14.0` を返し、検証済みキャッシュの `bin` が他の Bats より先に `PATH` にあることを確認 |

## 来歴

本版はユーザーの指示に基づき、OpenAI Codex が 2026 年 12 月 8 日に生成しました。現状のまま提供されます。
