# update-package-manager

[English](README.md) | 日本語

`package.json` の `packageManager` フィールドを最新のリリースへ更新する GitHub Action です。脆弱性の判定と、リリース直後の採用を見送る cooldown（任意）を備えています。

- npm、pnpm、Yarn、Bun に対応しています
- 新しいリリースをすぐに採用します。cooldown で数日待つこともでき、その場合も、既知の脆弱性を最初に修正したリリースは待たずに採用します
- 更新で修正される脆弱性を一覧にします
- `+sha512.…` のようなハッシュが付いていれば、あわせて更新します
- Dependabot のように、major、minor、patch のどれが上がったかを出力します
- Linux ランナーで、`bash`、`curl`、`jq` と一般的なコマンドだけで動きます

`.node-version` を同じように更新するには、[update-node-version](https://github.com/p-chan/update-node-version) を使ってください。

## 使い方

```yaml
name: Update package manager

on:
  schedule:
    - cron: "0 0 * * *"
  workflow_dispatch:

permissions:
  contents: write
  pull-requests: write

jobs:
  update:
    if: github.ref == 'refs/heads/main' # main はデフォルトブランチ名に置き換える
    runs-on: ubuntu-latest
    strategy:
      fail-fast: false
      matrix:
        include:
          - update-types: minor, patch
            branch: update-package-manager
          - update-types: major
            branch: update-package-manager-major
    steps:
      - uses: actions/checkout@v7
      - id: update
        uses: p-chan/update-package-manager@v0
        with:
          update-types: ${{ matrix.update-types }}
          pull-request-branch: ${{ matrix.branch }}
      # pnpm 12 以降では、「pnpm 12 以降」のステップをここに加える
      - uses: peter-evans/create-pull-request@v8
        with:
          branch: ${{ matrix.branch }}
          delete-branch: true
          title: ${{ steps.update.outputs.title }}
          commit-message: ${{ steps.update.outputs.title }}
          body: ${{ steps.update.outputs.body }}
          labels: ${{ steps.update.outputs.security == 'true' && 'security' || '' }}
```

matrix で、今のメジャーバージョンの中の更新と、メジャーアップデートを、別々の PR にします。2つのジョブは同じファイルを更新するので、1つのジョブのステップにまとめず、ジョブを分けたままにしてください。すべての更新を1つの PR で受け取るには、`strategy` と `update-types` を消し、`${{ matrix.branch }}` を `update-package-manager` などのブランチ名に置き換えてください。

`if` の条件は、ほかのブランチでの手動実行を飛ばします。そのまま実行すると、開いている PR のブランチを上書きしたり削除したりするためです。`peter-evans/create-pull-request` は、不要になった PR を閉じるために、更新がないときも実行します。

> [!NOTE]
> `GITHUB_TOKEN` で PR を作るには、リポジトリか Organization の設定の Actions > General で「Allow GitHub Actions to create and approve pull requests」を有効にしてください。
>
> `GITHUB_TOKEN` で作った PR のワークフローは、承認されるまで実行されません。承認なしで CI を実行するには、`peter-evans/create-pull-request` に GitHub App のトークンか Personal Access Token を渡してください。

### pnpm 12 以降

pnpm 12 は、`pnpm-lock.yaml` にも pnpm 自身のバージョンを記録します。`package.json` だけを更新すると、`pnpm install --frozen-lockfile` が `ERR_PNPM_FROZEN_LOCKFILE_WITH_OUTDATED_LOCKFILE` で失敗します。PR を作る前に lockfile も更新してください。

```yaml
      - if: steps.update.outputs.updated == 'true'
        uses: pnpm/action-setup@v6
      - if: steps.update.outputs.updated == 'true'
        run: pnpm install --lockfile-only
```

### `yarnPath` を使っている Yarn

`.yarnrc.yml` に `yarnPath` があると、Yarn は `packageManager` のバージョンではなく、そのファイルを実行します。この Action は `yarnPath` を更新しません。`yarnPath` を消して Corepack を使うか、自分で `yarn set version` を実行してください。

## 入力

| 名前 | 既定値 | 説明 |
| --- | --- | --- |
| `path` | `package.json` | `package.json` のパスです。 |
| `update-types` | `major, minor, patch` | 適用する更新の種類です。カンマで区切って指定します。この種類の更新のうち最も新しいリリースを使い、それより新しい他の種類のリリースは見送ります。`minor, patch` を指定すると、今のメジャーバージョンにとどまります。 |
| `cooldown` | `0` | リリース日（UTC）から何日たったら採用するかです。0 から 9999 まで指定できます。既知の脆弱性を最初に修正したリリースは待たずに採用します。[cooldown](#cooldown) を参照してください。 |
| `pull-request-branch` | | PR のブランチです。`peter-evans/create-pull-request` に渡すものと同じにします。指定すると、マージせずに閉じた PR の版は見送ります。[閉じた PR](#閉じた-pr)を参照してください。 |
| `token` | `${{ github.token }}` | GitHub Advisory Database と、`pull-request-branch` の PR を読むためのトークンです。PR を読むには `pull-requests: read` の権限が必要です。 |

## 出力

| 名前 | 説明 |
| --- | --- |
| `updated` | ファイルを更新したかどうか（`true` か `false`）です。 |
| `package-manager` | パッケージマネージャーの名前（`npm`、`pnpm`、`yarn`、`bun`）です。 |
| `current-version` | 更新前のバージョンです。ハッシュは含みません。 |
| `new-version` | 更新後のバージョンです。ハッシュは含みません。更新しなかったときは `current-version` と同じです。 |
| `update-type` | バージョンのどこが上がったか（`major`、`minor`、`patch`）です。更新しなかったときは空です。 |
| `security` | 更新で既知の脆弱性が修正されるかどうか（`true` か `false`）です。 |
| `cves` | 更新で修正される脆弱性の JSON 配列です。各要素は `ids`、`severity`、`description`、`url` を持ちます。 |
| `title` | 更新用の PR のタイトルです。Dependabot と同じ形式で、例：`chore(deps): bump pnpm from 11.9.0 to 11.29.1`。`security` が `true` のときは、コロンの後に `[security] ` が付きます。更新しなかったときは空です。 |
| `body` | 更新用の PR の本文（Markdown）です。各リリースと修正される脆弱性へのリンクを含みます。更新しなかったときは空です。 |

## 仕組み

### 採用するバージョン

npm レジストリの `latest` タグまでの、最も新しいリリースを使います。まだ `latest` になっていないリリース、プレリリース、非推奨のリリースは無視します。バージョンを下げることもありません。

- 古いメジャーバージョンでは、`latest-11` のようなタグがあれば、それを上限にします。pnpm にはこのタグがあります。
- 今のメジャーバージョンが `latest` より新しいときは、その中で更新します。
- Yarn 2 以降は [`@yarnpkg/cli-dist`](https://www.npmjs.com/package/@yarnpkg/cli-dist) として公開されているので、その `latest` タグを使います。Yarn 1.x からのメジャーアップデートではこのバージョンに上がり、[移行作業](https://yarnpkg.com/migration/guide)が必要です。1.x にとどまるには、`update-types: minor, patch` を指定してください。

### cooldown

既定では、リリースが出たらすぐに採用します。`cooldown` を指定すると、リリース日（UTC）からその日数がたってから採用します。PR を自動でマージするときに指定すると、不具合や悪意のあるコードが後から見つかるリリースを避けやすくなります。

今のバージョンの既知の脆弱性を最初に修正したリリースは、cooldown を待ちません。それより後のリリースは通常どおり待ちます。修正版がアドバイザリに書かれていない脆弱性では、次のリリースも待ちます。

### 閉じた PR

`pull-request-branch` を指定すると、PR をマージせずに閉じたときに、Dependabot と同じように、その PR の版を見送ります。それより新しい版が出たら、新しい PR でまた提案します。古い版を代わりに使うことはありません。

- 版は、action が PR の本文に埋め込む隠しコメントから読みます。
- マージした PR と、`peter-evans/create-pull-request` がブランチを削除して閉じた PR は数えません。PR が閉じられた前後5秒以内に同じアカウントがブランチを削除していれば、後者とみなします。
- 見送った版をやはり使いたいときは、PR のブランチを復元してから、PR を開き直してください。
- PR を読めないときは、警告を出していつもどおり更新します。

### ハッシュ

`pnpm@11.9.0+sha512.…` のようにハッシュが付いているときは、[Corepack](https://github.com/nodejs/corepack) が検証する、新しいバージョンの SHA-512 ハッシュに置き換えます。ほかのアルゴリズムのハッシュも SHA-512 にします。ハッシュが付いていないときは、付け加えません。

Corepack が Bun に対応していないため、Bun のハッシュには対応していません。

### ファイルの形式

`packageManager` には、`major.minor.patch` の完全なバージョンを書きます。後ろにハッシュを付けてもかまいません。範囲、タグ、プレリリース、URL を書くと失敗します。値だけを置き換え、ファイルのほかの部分は元のまま残します。

`devEngines.packageManager` には対応していません。

### データの取得元

| データ | 取得元 |
| --- | --- |
| リリース | [npm レジストリ](https://registry.npmjs.org) |
| 脆弱性 | [GitHub Advisory Database](https://github.com/advisories) |
| 閉じた PR | GitHub REST API（`pull-request-branch` を指定したときだけ） |

npm レジストリは必須です。ほかの取得元が使えないときは、警告を出してそのデータなしで続けます。

## 必要な環境

`bash`、`curl`、`jq`、`tar`、`gzip`、GNU coreutils がある Linux ランナーが必要です。GitHub が提供する Linux ランナーにはインストール済みです。Linux 以外のランナーには対応しておらず、実行すると失敗します。

## ライセンス

[MIT](LICENSE)
