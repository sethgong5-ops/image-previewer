# image-previewer

在 Neovim 里直接看代码引用的图片。两个视图：

- `:ImgInline`：每个图片 URL 所在行的下面垫三行，放缩略图。
- `:ImgTree [目录]`：把一个目录列成树：目录、文件，文件下面分“在这里定义的图片”和“在这里引用的图片”两组。两组都没有的文件不显示。

图片不一定要写成完整的 URL：

- 代码里直接写 uuid 的项目，配置一组 URL 模板就行（见“用 uuid 表示图片的项目”）。
- 常量定义在 `constants.ts`，在 TSX 里引用，引用的那一行下面也会显示图片（见“在引用的地方显示”）。
- `getImg("xxx")` 这类项目自己的写法，用几行 Lua 告诉插件怎么换成 URL（见“解析器”）。

![行内缩略图](docs/inline.png)
![目录树](docs/tree.png)

## 需要什么

- Neovim 0.9 及以上（在 0.9.5 和 0.13.0 上跑过，见“验证过什么”）。
- 支持 kitty 图形协议里 Unicode 占位符的终端：kitty 0.28+、Ghostty，以及基于 libghostty 的终端。
- `termguicolors` 打开。
- `curl`。
- ImageMagick（`magick` 或 `convert`）：JPEG、GIF、WebP 等要靠它转成 PNG，也靠它缩小，播放动图时靠它拆帧。没有它只能显示 PNG，动图只显示第一帧。
- 可选：`rsvg-convert`（SVG 更清楚），`rg`（`:ImgTree` 会遵守 `.gitignore`）。

装好后跑一次 `:checkhealth image_preview`，它会逐项告诉你缺什么。

## 安装

lazy.nvim：

```lua
{
  "sethgong5-ops/image-previewer",
  main = "image_preview",
  cmd = { "ImgInline", "ImgTree", "ImgGroup" },
  keys = {
    { "<leader>i", "<cmd>ImgInline<cr>", desc = "行内缩略图开关" },
    { "<leader>I", "<cmd>ImgTree<cr>", desc = "图片目录树" },
  },
  opts = {},
}
```

不用插件管理器也行，把仓库克隆下来，目录加进 `runtimepath` 即可。`setup()` 可以不调，默认值都能用。

## 用法

### 行内缩略图

| 命令 | 作用 |
| --- | --- |
| `:ImgInline` | 开或关，对所有文件生效 |
| `:ImgInline on` / `off` | 开 / 关 |
| `:ImgInline refresh` | 当前文件重新扫描，失败的图再试一次 |

这是一个全局开关。打开之后，窗口里已有的文件、之后切换过去和新打开的文件都显示缩略图，不用每个文件再开一次；关掉时所有文件一起关。它只管普通的文件，目录树、终端、帮助、quickfix 这类窗口不受影响。开关的状态不保存，下次启动 Neovim 时是关的。

只想控制某一个 buffer，用 Lua：`require("image_preview").inline("on", bufnr)`，`"off"` 同理。

打开时所有图片行下面先留好位置，所以图陆续到的时候代码不会跳。只下载窗口附近的图，滚到哪里加载到哪里。下载失败的行只占一行，写明原因，比如 `✗ notFound: HTTP 404`。

图片从这一行的缩进处开始放，一行有几张就从左到右依次排开。缩进只看行首的空白，所以别的插件插进行里的文字（比如 inlay hint）不会把图挤走。

每张缩略图右边写着原图有多大，分两行：上面是像素尺寸，下面是文件大小，比如 `1200×630` 和 `28 KB`。说的是原图，不是缩小后的缩略图。成组显示的图（`IMAGES[key]` 那种）挨得近，不写。不想要这两行，设 `inline = { info = false }`。

### 目录树

`:ImgTree src/`，不给目录就用当前目录。它开在一个新标签页里。

不给目录、而当前文件又不在当前目录下面时（比如在别处启动了 Neovim，再打开项目里的文件），显示的是这个文件所在的项目：往上找到第一个有 `.git` 或 `package.json` 的目录；找不到就用文件所在的目录。

打开时停在当前文件上：通往它的各级目录和它自己展开，光标落在这个文件那一行，右边铺开它的图。光标所在的那一行如果有图（定义或引用都算），就直接停在那张图上，右边是它的大图。别的文件保持折叠，也不会因此去加载。

- 当前文件自己没有图时，它不在树里，就停在它所在的目录上，右边铺开这个目录下的图。这个目录也没有图，就停在往上最近的一个有图的目录上。
- 当前文件不在显示的目录里（比如 `:ImgTree some/dir` 给了别的目录），就停在最上面。
- 索引还没建完时树先打开，等这个文件出现了再跳过去。这之前你自己动过光标，或者展开、折叠过什么，就不再跳。
- 每次打开都按当时所在的文件来。经符号链接打开的文件或目录也认得出来。
- `:ImgGroup` 打开的是那一组图，不受影响。
- 不想要这个行为：`tree = { reveal = false }`。

每个文件下面最多两组：

- `defined here`：图片写在这个文件里（URL、uuid、解析器匹配到的）。每张图右边写着它被引用了几次：`3 uses`、`0 uses`，或者 `may be used`。
- `used here`：这个文件引用了别处定义的常量。每行右边是引用所在的行号，和定义所在的文件、行号。

`may be used` 的意思是：没有哪一处直接点名用它，但有 `IMAGES[key]`、`Object.values(IMAGES)` 这类写法用到了它所在的整组，所以不能算没人用。引用次数是整个项目的，不只是树里显示的这个目录。刚打开时次数还没算出来，那时不显示数字，不会先显示一个 0。JSX 里直接写死的 URL 没有名字，谈不上被引用，所以不标次数。

| 键 | 作用 |
| --- | --- |
| `j` `k` | 移动 |
| `Enter` `o` | 目录、文件、分组：展开或折叠。图片：跳到它所在的行（引用就跳到引用的那一行） |
| `gd` | 跳到图片定义的地方 |
| `gr` | 把引用这张图的地方列进 quickfix |
| `l` / `h` | 展开 / 折叠（已折叠时跳到上一级） |
| `Tab` | 在“右侧预览”和“树里直接放缩略图”之间切换 |
| `E` / `W` | 展开 / 折叠所有文件 |
| `R` | 重新读一遍项目（只读改过的文件），失败的图再试一次 |
| `q` | 关闭 |

光标在图片上，右边是这张的大图、尺寸、格式、大小、所在文件和行、解析出来的 URL。光标在文件、分组或目录上，右边铺开它下面的图。

文件默认是折叠的，行右边写着数量，比如 `12 · 5 used` 是定义了 12 张、引用了 5 处。文件超过 200 个时目录也默认折叠，通往当前文件的那几层除外。只有展开的部分才会生成行、下载图片，所以项目里有上万张图也不会一下子全部加载。

![网格](docs/tree-grid.png)
![树内缩略图](docs/tree-thumbs.png)
![引用](docs/refs-tree.png)

### 看一整组

行内视图对 `IMAGES[key]` 这类写法只显示前三张。把光标放在那一行，`:ImgGroup` 会打开目录树，只列这一组，右边是全部图片的网格。可以给它配一个键：

```lua
vim.keymap.set("n", "<leader>ig", "<cmd>ImgGroup<cr>", { desc = "这一行用到的整组图片" })
```

![一整组](docs/refs-group.png)

### 其他命令

- `:ImgRedraw`：把图重新发给终端。终端被清屏、tmux 重新 attach 之后用。
- `:ImgCacheClear`：删掉磁盘上的缓存，包括下载的图片和名字索引。

## 动图

GIF、动态 WebP 和 APNG 都会播放。APNG 的文件名通常也是 `.png`，插件看的是文件内容，不看后缀。

![屏幕上的动图都在播放](docs/animation.png)

屏幕上看得见的动图都一直循环播放，不管光标在哪里：行内缩略图，目录树里的大图、网格和树内缩略图都是。循环不看文件里写的次数。行内的动图旁边标着 `▶ 24`，意思是这是动图，一共 24 帧；标成 `⏸ 24` 的是没在播放的（见下面的上限，或者播放被关掉了）。目录树里，帧数写在图片的说明里，比如 `GIF · 24 frames`。

播放这件事交给终端做。插件把每一帧发给终端一次，告诉它每帧停多久，然后让它循环播放，用的是 kitty 图形协议里的动画指令。之后换帧全由终端完成，Neovim 不用再做什么。

第一次播放一张动图，要先把它拆成一帧帧完整的 PNG，放进缓存目录，以后直接用。GIF 和 WebP 由 ImageMagick 拆。APNG 是插件自己按 APNG 的规则拆开，再让 ImageMagick 拼成完整的帧，不需要 ffmpeg。拆的这段时间图先停在第一帧。

一个文件里可以有几百张动图，所以有几道限制，免得把终端塞满，也免得 Neovim 卡住：

- 只播放窗口里看得见的。一张图要在屏幕上停留 0.12 秒以上才会开始处理，快速翻页时路过的图什么都不做。
- 滚出屏幕的动图先留在终端里，马上滚回来不用重发；离开屏幕满 20 秒就从终端里删掉，再回来时从磁盘上的帧重新发。
- 终端里所有动图的像素加起来不超过 `animation.total_bytes`（默认 160 MB）。满了就先删不在屏幕上的；如果屏幕上的这些已经占满，新来的那张停在第一帧，标成 `⏸`。
- 缩略图最多 `animation.thumb_frames`（默认 60）帧，大图最多 `animation.max_frames`（默认 120）帧，超过就均匀抽帧，总时长不变。
- 单张动图所有帧的像素超过 `animation.max_bytes`（默认 64 MB）时，把每帧缩小再发，终端会把它放大回原来占的格数。
- 动图一张接一张地发给终端，不同时发。终端读不到缓存文件、只能直接发数据时（经 SSH，或在 Rex 里），每次只写几毫秒就让出来，一张动图最多发 6 MB，超过就再隔一帧丢一帧。

不想播放就设 `animation = { enabled = false }`，动图会停在第一帧。

终端要认得 kitty 的动画指令才会动。kitty 认得；Rex 里手动试过，会播放；Ghostty 的发布说明写的是从 1.4 起支持。不认得的终端里，动图停在第一帧，和没有这个功能时一样。拆帧失败时（比如没装 ImageMagick）也是停在第一帧，标成 `⏸`，目录树的大图下面会写明原因；`:ImgInline refresh` 会再试一次。

## 用 uuid 表示图片的项目

插件自己会找代码里的 uuid（`xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx` 这种字面量）。项目只需要告诉它 URL 怎么拼，在项目根目录的 `.nvim.lua` 里写：

```lua
-- <项目>/.nvim.lua
require("image_preview").setup({
  uuid = {
    urls = {
      "https://cdn-a.example.com/{id}.png",
      "https://cdn-b.example.com/images/{id}",
    },
  },
})
```

```lua
-- init.lua：让 Neovim 读项目里的 .nvim.lua
vim.o.exrc = true
```

第一次打开项目时 Neovim 会问是否信任这个文件（`:trust`）。

规则只有几条：

- 模板要写完整，`{id}` 的位置换成 uuid。有的 CDN 要扩展名，有的要带参数，所以不是只写前缀。
- 模板按顺序试。只有服务器明确说没有这张图（404、410，以及有些存储服务用的 403），或者返回的不是图片，才试下一个。
- 超时和断网算出错，会在那一行写明原因，不会被记成“没有”。
- 哪个模板找到了图会记下来，下次直接用它。
- 所有模板都没有这张图，就什么都不显示。代码里的 uuid 不一定是图片，比如测试数据和实验开关。

`setup()` 可以调多次，各次的设置会合在一起。所以 lazy.nvim 的 `opts` 里放个人设置，项目的 `.nvim.lua` 里放 `uuid.urls`，谁先谁后都可以。

## 在引用的地方显示

常量在一个文件里定义，在另一个文件里用：

```ts
// constants.ts
export const IMAGES = {
  hero: "2f1c0a1e-7d0b-4c59-9a55-0d2c1c3f6b10",
  logo: "https://cdn.example.com/logo.svg",
};
```

```tsx
// Banner.tsx
import { IMAGES } from "./constants";

<img src={IMAGES.hero} />   // 这一行下面也显示图片
```

![在引用的地方显示](docs/refs.png)

这个功能默认开着，不需要语言服务器。做法是读文本：

1. 把项目里的文件读一遍，记下哪些常量的值是图片，叫什么名字，在哪个文件。这份名字索引在后台分小段建，每段约 10 毫秒，不卡编辑器。文件保存后只重读那一个文件。
   索引存在缓存目录里，每个项目一个文件。下次启动时只比较每个文件的修改时间和大小，变了的才重读。缓存文件损坏、插件版本变了、`uuid.urls` 或解析器变了，都会整个重建。`index_cache = false` 可以关掉。
2. 看当前文件 `import` 了哪些名字（`as` 改名、`import * as X`、默认导入、`require`、`export { A as B } from` 都会跟过去），再找这些名字在哪些行被用到。

能认的定义写法：`const X = "…"`、对象（可以嵌套）、数组、`enum`、`new Map([["key", "…"]])`，外面包一层 `Object.freeze(...)` 之类的函数也可以。

显示上的几个选择：

- `import` 那一行和 `const { hero } = IMAGES` 这种解构的行不显示，用到 `hero` 的行才显示。
- 同一行里同一张图只显示一次。
- `IMAGES[key]`、`Object.values(IMAGES).map(...)`、把整个 `IMAGES` 传给别的函数：具体是哪张图要运行时才知道，所以显示这一组的前三张，后面写 `+N` 表示还有几张。`:ImgGroup` 看全部。
- 文件自己定义的常量，在本文件后面用到时也显示。

![成组的引用](docs/refs-groups.png)

只读文本看不出来的情况：

- 局部变量和导入的常量重名时，会把局部变量也当成那个常量。
- 两个文件导出了同名常量，而 `import` 的路径对不上任何一个（比如中间隔了 `export * from` 的 index 文件，或者路径别名不是按目录结构来的），两张图都会显示。
- 把常量先赋给另一个变量再用（`const src = IMAGES.hero; <img src={src} />`），只有赋值那一行显示。
- 函数的返回值、拼接出来的字符串。

前两种情况可以交给语言服务器判断：

```lua
require("image_preview").setup({ lsp = true })
```

打开后，屏幕上的每处引用会再问一次当前 buffer 的语言服务器“定义在哪”（`textDocument/definition`），以它的回答为准；它还没准备好或者答不上来时，用文本的结果。这个选项默认关闭，关着的时候插件不会向任何语言服务器发请求。

不想要引用功能，设 `references = false`。

## 图片加载好之后的事件

插件自己不做检查。每张图的原始文件下载到磁盘后，它会触发一次 `User` 自动命令 `ImagePreviewLoaded`，你或者别的插件可以接着做自己的事，比如检查动图开头结尾有没有空白帧，再用 `vim.diagnostic` 报出来。

```lua
vim.api.nvim_create_autocmd("User", {
  pattern = "ImagePreviewLoaded",
  callback = function(ev)
    local img = ev.data
    -- img.path    原始文件在磁盘上的路径（不是给终端用的缩略图）
    -- img.url     图片的 URL
    -- img.format  "png" "jpeg" "gif" "webp" "svg" ...
    -- img.frames  动图的帧数；不是动图时是 nil
    -- img.buf     图片所在的 buffer；从目录树触发时是 nil
    -- img.file    图片所在的文件
    -- img.lnum    所在的行
  end,
})
```

图片在一个地方出现，就触发一次；从磁盘缓存里读到的也会触发；重画不会重复触发。回调里出错不影响画图。

## 解析器

解析分三层。

插件自己认两种东西：完整的图片 URL，也就是 `http(s)://` 开头、路径以图片扩展名结尾的字符串；以及配置了 `uuid.urls` 之后的 uuid。

其他项目特有的写法由你注册解析器。一个解析器是两样东西：一个 Lua pattern，和一个把捕获到的内容变成 URL 的函数。

```lua
require("image_preview").add_resolver({
  name = "getImg",
  pattern = [[getImg%(%s*["']([%w%-]+)["']%s*%)]],
  resolve = function(id, ctx)
    return "https://cdn.example.com/images/" .. id .. ".png"
  end,
})
```

- `pattern` 可以是一个 pattern，也可以是一组。第一个捕获传给 `resolve`；没有捕获就传整段匹配。
- `ctx` 里有 `file`、`line`、`lnum`、`captures`（全部捕获）。
- `resolve` 返回 URL；返回 `nil` 表示这处不是图片。也可以返回本地文件的绝对路径。
- `resolve` 也可以返回一组 URL，插件按顺序试，规则和上面的 uuid 模板一样。
- `resolve` 还可以一次给出几张图，并说它们显示多大，见下面“几张图和显示大小”。
- 同名的解析器后注册的覆盖先注册的。
- 解析器和内置规则匹配到同一段文字时，解析器优先。

规则跟着项目走，所以和 `uuid.urls` 一样，放在项目根目录的 `.nvim.lua` 里最合适。也可以把解析器写进 `setup({ resolvers = { ... } })`。

后面的下载、缓存、渲染都不知道 URL 是怎么来的。视图拿到的是一条条记录，每条带着 `kind`：`definition` 表示图片写在这一行，`reference` 表示这一行用了别处定义的常量，并带着定义所在的文件和行。视图不关心记录是怎么找出来的。

### 几张图和显示大小

一处匹配可以对应几张图，比如一个组件的几种状态各有一张截图。解析器返回一张带 `images` 的表，里面有几张，行内就并排显示几张：

```lua
require("image_preview").add_resolver({
  name = "preview",
  pattern = "@preview%s+(%w+)",   -- 比如注释里的 @preview Button
  resolve = function(name, ctx)
    local dir = vim.fs.dirname(ctx.file) .. "/__previews__/" .. name
    return {
      images = { dir .. "/default.png", dir .. "/disabled.png" },
      rows = 10,       -- 这几张图最高占 10 行
      max_cols = 60,   -- 最宽 60 格
    }
  end,
})
```

![一处匹配的两张图并排显示，比默认的大](docs/variants.png)

`images` 里的每一项和单张图的写法一样：一个地址，或者一组按顺序试的地址。所以直接返回一组地址的意思没有变，仍然是“同一张图，哪个地址有就用哪个”。

`rows` 和 `max_cols` 说的是这个解析器的图在行内显示多大，都可以不写，不写就用 `inline.rows` 和 `inline.max_cols`。只给一张图定大小，可以写成 `{ "/绝对路径/x.png", rows = 10 }`。最多 100 行、297 格。

显示得大的图，缩略图也按大的尺寸另做一份，不是把小图拉大。同一张图在别处按默认大小显示时，用的还是小的那份。

一行里的图高矮不一样时，按最高的那张留位置，矮的下面空着。

这样的图被常量引用到别的文件里时，在引用的地方也是这几张、这个大小。目录树里每张图各占一行，名字是它的文件名；树里的缩略图和大图预览用树自己的大小，不受影响。

## 本地图片

插件自己不认相对路径。同一个 `./logo.png`，是相对当前文件、相对项目根目录，还是打包工具里配的别名，只有项目自己知道。所以这一步交给解析器：它把代码里的写法换成绝对路径，插件只管把那个文件显示出来。

下面这个解析器认相对当前文件的图片路径，比如 `import logo from "./assets/logo.png"`：

```lua
require("image_preview").add_resolver({
  name = "relative",
  pattern = [=[["'](%.%.?/[^"']+%.%a+)["']]=],
  resolve = function(rel, ctx)
    local images = { png = true, jpg = true, jpeg = true, gif = true, webp = true, svg = true }
    if not ctx.file or not images[rel:match("%.(%a+)$"):lower()] then
      return nil
    end
    return vim.fn.simplify(vim.fs.dirname(ctx.file) .. "/" .. rel)
  end,
})
```

别名同理：把 `@/` 换成项目里 `src` 目录的绝对路径，再返回。

本地图片不会被复制进缓存，原图就从它所在的位置读。缓存里存的只有缩小后的 PNG 和动图拆出的帧。

这些缓存文件是按原图的路径、修改时间和大小起名的。原图一改，下一次重画就按新的原图重做，不用清缓存。重画发生在滚动、编辑、切换文件、从别的程序切回 Neovim 的时候。在 tmux 里，切回来这一条要先 `set -g focus-events on`。

原图改掉之后，旧的缩略图还留在缓存目录里，`:ImgCacheClear` 时一起删。

## 配置

下面是默认值，只写要改的项。

```lua
require("image_preview").setup({
  backend = "auto",      -- "auto" 认得终端才画图；"kitty" 强制画；"none" 只显示文字
  transfer = "auto",     -- "file" 把缓存文件的路径交给终端；"direct" 直接发图片数据。auto 在 SSH 下用 direct
  cell_size = nil,       -- { 宽, 高 }，一个字符格的像素。默认向终端问，图被拉伸时再手动设
  uuid = { urls = {} },  -- 带 {id} 的 URL 模板；空着就不看 uuid
  references = true,     -- 在引用常量的地方也显示图片
  lsp = false,           -- 引用再让语言服务器确认一遍；关着时不发任何 LSP 请求
  index_cache = true,    -- 名字索引存到缓存目录，下次启动只读改过的文件
  animation = {
    enabled = true,      -- 屏幕上的动图一直循环播放
    max_frames = 120,    -- 大图的帧数超过它就抽帧
    thumb_frames = 60,   -- 缩略图的帧数上限
    max_bytes = 64 * 1024 * 1024,     -- 一张动图所有帧的像素总量上限（每像素 4 字节），超过就缩小
    total_bytes = 160 * 1024 * 1024,  -- 终端里所有动图合起来的上限
  },
  resolvers = {},
  extensions = { "png", "jpg", "jpeg", "gif", "webp", "svg", "avif", "bmp", "ico" },
  inline = {
    rows = 3,            -- 缩略图占几行
    max_cols = 24,       -- 最宽几格
    margin = 20,         -- 窗口外多少行以内也提前加载
    info = true,         -- 缩略图右边写原图的像素尺寸和文件大小
  },
  tree = {
    width = 0.42,        -- 树窗口宽度：小于 1 是屏幕比例，大于 1 是列数
    thumb_cols = 12,
    thumb_rows = 3,
    reveal = true,       -- 打开时停在当前文件上
    ignore = { ".git", "node_modules", "dist", "build" },  -- 还有几个，见 config.lua
    files = { "ts", "tsx", "js", "jsx", "vue", "css" },    -- 还有二十多种，见 config.lua
    max_file_size = 512 * 1024,
  },
  download = {
    timeout = 20,
    max_size = 20 * 1024 * 1024,
    concurrency = 6,
    curl_args = {},      -- 例如 { "-H", "Authorization: Bearer xxx" }
  },
  cache_dir = nil,       -- 默认 stdpath("cache")/image_preview
})
```

完整列表在 `lua/image_preview/config.lua`。

### tmux

```tmux
set -g allow-passthrough on
set -as terminal-features ",*:RGB"
```

需要 tmux 3.3 以上。

## 它是怎么画图的

图片先下载到缓存，转成适合大小的 PNG，然后发给终端，并给它一个数字 id。

之后在要显示图的地方写一种特殊字符 U+10EEEE。字符的前景色就是那个 id，字符上的两个组合符号说明它是图的第几行第几列。终端看到这些格子，就把图的对应部分画上去。

好处是这些格子对 Neovim 来说只是普通文字。滚动、分屏、重绘都由 Neovim 照常处理，图自然跟着走，插件不用自己算屏幕坐标。行内缩略图就是 `virt_lines` 里的这种文字。

模块划分：

| 文件 | 管什么 |
| --- | --- |
| `scan.lua` | 在文本里找图片（定义）：解析器、内置 URL 规则、uuid |
| `defs.lua` | 给定义起名字：属于哪个常量，下面哪个 key |
| `index.lua` | 整个项目的名字索引：哪个常量在哪个文件里是哪些图，谁引用了它；缓存文件 |
| `usage.lua` | 读一个文件的文本：导入了哪些名字，在哪里用到 |
| `refs.lua` | 引用：把当前 buffer 里用到的名字交给索引换成图片；可选的 LSP 确认 |
| `files.lua` | 列出项目里要读的文件 |
| `fetch.lua` | curl 下载、磁盘缓存、转 PNG、拆出动图的各帧 |
| `imginfo.lua` | 从文件头读格式和尺寸 |
| `anim.lua` | 从文件里读出是不是动图、有几帧、每帧多久；把 APNG 拆成一帧一个 PNG |
| `loader.lua` | 每张图的状态（加载中、好了、失败），通知视图 |
| `kitty.lua` | 协议：转义序列和占位符文字 |
| `images.lua` | 哪些图已经发给终端，id 和高亮组；太久没用的从终端里释放 |
| `player.lua` | 播放动图：屏幕上有哪些，要来各帧，一张张发给终端；总量上限，离开屏幕久了就删掉 |
| `term.lua` | 终端识别、格子像素大小、往终端写 |
| `inline.lua` | 行内缩略图 |
| `tree.lua` | 目录树和预览 |

## 测试

```sh
nvim --headless -u NONE -l tests/run.lua          # 全部
nvim --headless -u NONE -l tests/run.lua scan     # 只跑一组：scan kitty fetch inline tree uuid defs refs index anim
```

不依赖 plenary。需要 `python3`（本地起一个 HTTP 服务器提供样例图片）、`curl`、ImageMagick、`rsvg-convert`。测试里终端是假的，只记录写出去的内容。

`tests/manual/` 里是要真实环境的检查：

- `sh tests/manual/kitty-screenshots.sh [输出目录]`：在虚拟显示器（Xvfb）里起 kitty 和 Neovim，打开各个视图并截图。加 `IMG_TMUX=1 IMG_TRANSFER=direct` 走 tmux 和直接发数据。
- `python3 tests/manual/pty_write.py`：比较几种往终端写大块数据的方式哪种能写全。
- `LSP_CMD="typescript-language-server --stdio" nvim --headless -u NONE -l tests/manual/lsp_real.lua`：`lsp = true` 接一个真实的 TypeScript 语言服务器，逐行对比文本的结果和确认后的结果。
- `sh tests/manual/apng/compare.sh`：`make_apng.py` 造几个 APNG，各种摆放方式都用到，同时按 APNG 的规则算出每一帧应有的样子；脚本让插件拆帧，再逐帧比较。
- `sh tests/manual/animation/bench.sh`：造 120 张动图（要 ffmpeg），在 kitty 里打开、快速翻页、逐行滚动，报告 Neovim 最长停了多久、往终端写了多少、终端里同时有多少张动图。加 `IMG_TRANSFER=direct`、`IMG_TMUX=1` 换传输方式。
- `tests/manual/scale/`：造一个一万张图的项目（`gen.js`），在 Neovim 里量索引（`index.lua`）和两个视图（`views.lua`）的耗时。用法写在各文件开头。

## 验证过什么，没验证过什么

验证过（Ubuntu 24.04，kitty 0.32.2，tmux 3.4；Neovim 0.9.5 和 0.13.0 各做了一遍）：

- 163 项自动测试：解析器、URL 规则、uuid 和模板、下载和缓存、本地图片（相对路径的解析器、原图改了之后重做缩略图、原先不存在的文件出现后能显示）、解析器一次给出几张图和显示大小（并排显示、大图另做缩略图、高矮不同的图同在一行、引用处和缓存文件里都保留）、协议编码、定义的名字、名字索引和它的缓存文件、引用（纯文本，以及接一个测试里的假语言服务器）、行内视图的 extmark（图从行的缩进处开始，行内虚拟文字不影响它；缩略图旁边的原图尺寸和大小）、行内开关对所有文件生效（之后打开的文件、分屏、不是文件的 buffer、从目录树里关掉）、树的结构和按键、树打开时停在当前文件（光标所在行的图、只引用不定义的文件、没有图的文件停在所在目录、不在当前目录下的文件显示它的项目、符号链接、`[id]` 这类目录名、文件很多的项目、用户先动了光标）、预览内容、缩略图的释放、加载事件、动图（识别、拆帧、发给终端的指令、屏幕上的都播放、滚出屏幕后的保留和释放、总量上限）。
- 在真实的 kitty 里截图看过：行内缩略图（PNG、JPEG、GIF、SVG、`getImg()`、404、uuid、TSX 里的引用和成组的引用）、滚动、分屏、关闭、打开开关后换一个文件；目录树打开时停在当前文件和光标所在行的那张图上、从没有图的文件打开时停在它的目录上、从当前目录之外的文件打开、两个分组、引用次数、大图预览、网格、树内缩略图、`:ImgGroup`。`docs/` 里的图就是这些截图。
- 动图在真实的 kitty 里看过：GIF、WebP、APNG 三种，隔 0.3 秒截两张图，屏幕上每张动图都在变，不管光标在哪；关掉播放后，或者只有静止的图时，两张截图完全一样。行内、目录树的大图、网格、树内缩略图都看过。
- 同样的检查在 tmux 里做过，两种传输方式（路径、直接发数据）都看过，动图也在内。
- APNG 拆帧和按规则算出的参考帧逐帧比过：5 个文件 66 帧，全部一致（`tests/manual/apng/compare.sh`）。
- 0.13.0 上 `:checkhealth vim.deprecated` 没有报废弃的调用。
- `lsp = true` 接过两个真实的语言服务器：typescript-language-server 6.1.0 配 TypeScript 5.9.3，和 TypeScript 7.1.2 自带的 `tsc --lsp`。同名常量靠它分清了；TypeScript 5.9 刚启动时答不上来，过一两秒重问就有了。

一万张图的项目（造出来的：10,000 个 `export const` 分在 20 个文件里，另有 2,000 个引用它们的 TSX 文件，一共 40 MB），在 Neovim 0.13.0 里量的：

| 做什么 | 耗时 |
| --- | --- |
| 第一次建索引（名字加引用） | 2 到 3 秒，分成几百段，每段约 10 毫秒 |
| 之后每次启动，读缓存文件（3.9 MB） | 0.13 秒；改过两个文件时 0.15 秒 |
| 保存一个常量文件后更新索引 | 约 15 毫秒 |
| 打开一个 TSX 文件，算出它的引用 | 不到 1 毫秒 |
| 目录树：展开有 2,020 个文件的目录 | 约 20 毫秒 |
| 目录树：展开一个有 500 张图的文件 | 约 30 毫秒 |
| 树内缩略图，一路翻完 500 张 | 最慢的一次重画约 0.1 秒 |

翻完那 500 张，下载的只有翻到过的那些；终端里同时留着的缩略图不超过 256 张，高亮组一共只建过 257 个。统计“谁引用了谁”要 50 毫秒左右，这一步目前是一次做完的，没有分段。

动图拆帧的耗时（拆一次，之后用缓存；这段时间 Neovim 不卡，图先停在第一帧）：60 帧、480×270 的 GIF、WebP、APNG，缩略图大小约 0.5 秒，大图 0.7 到 1.2 秒。300 帧、800×600 的 GIF 抽成 100 帧，大图 6.7 秒。

一个文件 120 张动图（60 帧、480×270，三种格式各 40 张），在 kitty 里用 `tests/manual/animation/bench.sh` 量的：

| 做什么 | 结果 |
| --- | --- |
| 打开文件，第一屏 12 张都播起来 | 终端里 12 张，约 20 MB 像素 |
| 每秒 5 页连翻 10 页到底，再翻回来 | 路过的也开始播；终端里最多 46 张，77 MB |
| 再逐行滚 40 行 | 终端里最多 72 张，120 MB，没到 160 MB 的上限 |
| 直接发数据时写给终端的量 | 第一屏 7 MB，一张动图的缩略图约 0.6 MB |
| Neovim 最长一次没反应 | 多数时候 20 到 50 毫秒 |

最后一行要说明：这台测试机只有 4 核，kitty 又是用软件渲染画几十张动图，旁边一个什么都不加载的 Neovim 同时也会被卡 20 到 40 毫秒，所以这个数主要是机器的噪声。有几次逐行滚动时出现过一次 0.13 到 0.18 秒的停顿，没能稳定重现；记录下来的那几次里，停顿期间插件自己的代码只跑了 1 到 11 毫秒。路径和直接发数据两种方式、tmux 内外，结果差不多。

没验证过：

- **Neovim 0.10 到 0.12。**两头的 0.9.5 和 0.13.0 都过了，中间的版本没单独跑。
- **Rex、Ghostty。**自动检查和截图都只在 kitty 里做。Rex（用的是 Ghostty 的内核）里手动试过动图，会播放；播放很多动图时 Rex 占多少 CPU 没量过，其余视图也没有在 Rex 里逐项对过。Ghostty 本身没试过。Rex 按 `TERM` 里含 `rex` 或有 `REX_SERVER` 环境变量来识别，并且默认直接发数据（它的会话可能跑在另一台机器上）。这个识别依据来自一篇介绍文章，不是 Rex 自己的文档。认不出来时设 `backend = "kitty"`。
- **macOS。**格子像素大小用 `ioctl` 问终端，macOS 上用的常量和 Linux 不同，那一支没跑过。
- **经 SSH 使用。**直接发数据这条路在本机 tmux 里看过，没有真的隔着 SSH。
- Windows 原生不支持。WSL 里只要终端支持就应该可以，没试过。

## 已知限制

- 动图离开屏幕后还会在终端里留 20 秒（看不见，但终端仍在给它换帧），之后才删掉。
- 终端里所有动图加起来有上限（默认 160 MB）。一屏能放下的缩略图远到不了这个数；真到了，新来的动图停在第一帧，标成 `⏸`。
- APNG 是在 Neovim 里拆开的，1 MB 大约停 10 毫秒。几十 MB 的 APNG 第一次播放时会顿一下。
- 引用是读文本得出的，看不出来的情况见“在引用的地方显示”。只认 JavaScript 和 TypeScript 的 `import` / `require` 写法。
- 目录树里 uuid 超过 200 个时，不会一次问完哪些是图片：某个 uuid 所在的行滚到屏幕上才去问，在那之前它先算作图片。
- 引用次数来自文本索引，`lsp = true` 只修正屏幕上的行内显示，不改目录树里的次数。
- 只认 URL。`import logo from "./logo.png"` 这种相对路径不认，要写一个返回绝对路径的解析器，见“本地图片”。
- 经 SSH 或在 Rex 里，图片数据是同步写给终端的。大图预览（最大 1600×1200）会让 Neovim 停一下。
- 窗口比缩略图窄时，图会被截断。
- 终端里同时只保留最近 8 张大图和 256 张缩略图，再早的会被释放，回头看时从磁盘缓存重新发送。正显示在屏幕上的不会被释放。

## 写的过程中踩到的一个坑

Neovim 的 stdout 和 stderr 是非阻塞的。一次写几十 KB 的图片数据，终端来不及读时会只写进去一半，而 Neovim 的界面进程同时也在往同一个终端写，两边的内容会夹在一起，转义序列就坏了。`io.stdout:write` 和 `nvim_chan_send(v:stderr, ...)` 都有这个问题。

现在的做法分两种。新版 Neovim 有 `nvim_ui_send`，由界面进程自己按顺序写出去，优先用它；在 0.13.0 上试过，300 KB 一次写全。没有这个函数的旧版，另开一个指向同一个终端设备的文件描述符，保持阻塞模式，每个转义序列一次 `write`。`tests/manual/pty_write.py` 可以重现这个对比。

## 许可证

MIT，见 [LICENSE](LICENSE)。
