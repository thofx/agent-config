# 构建、热更新与检查工具

## HMR 累积态破坏 scoped 样式

现象：连续修改多个 `.vue`、`.css` 后，某个页面布局完全错乱，元素偏移、宽度撑满、scoped 样式失效。

处理顺序：

1. 先硬刷新（Ctrl+Shift+R，macOS 为 Cmd+Shift+R）。恢复正常就是 HMR 累积态，不用改代码。
2. 仍异常，重启 dev server 再看。
3. 还不恢复才当成真实问题排查代码。不要跳过第 1 步就开始改样式，也不要不排查就断言是 HMR。
4. 只有项目用了 PWA 或 Service Worker，才需要到 DevTools 的 Application 面板注销它。

`<style scoped src="...">` 引用外部文件时更容易丢失 `data-v-xxx`，优先把 scoped 样式写在组件内。

类似现象：dev server 运行中给聚合导出文件新增导出，页面拿到 `undefined` 而白屏，类型检查和 lint 却全部通过。重启 dev server，仍不行就删除 `node_modules/.vite`。

## 环境变量

- `VITE_` 前缀的变量会以明文进入产物，密钥、口令、内网地址不能用这个前缀。也不要用 `define` 注入整个 `process.env`。
- `import.meta.env.VITE_X` 永远是字符串，`'false'` 为真。写 `=== 'true'`。
- 变量在构建时写死，改服务器环境变量不影响已构建的包。需要运行时配置就加载一份 `config.json`，或由服务端注入。
- `vite.config.ts` 里读 `.env` 用 `loadEnv(mode, process.cwd(), '')`。`.env.local` 不提交。
- `server.proxy` 只在开发时有效，生产环境的转发要在 nginx 或网关配置。

## 静态资源与部署路径

- 模板里 `:src="'@/assets/' + name + '.png'"` 不经过构建处理，生产环境 404。用 `new URL(`./icons/${name}.png`, import.meta.url).href`（不包含子目录），或 `import.meta.glob`。
- `public/` 下的文件用绝对路径引用，部署在子路径时要拼 `import.meta.env.BASE_URL`。
- 部署到子路径要同时设置 Vite 的 `base` 和 `createWebHistory(import.meta.env.BASE_URL)`。
- history 模式需要服务器把未知路径回退到 `index.html`，但不要把缺失的 js、css 也回退成 HTML。

## 发版后旧页面白屏

旧页面懒加载时，请求的分包已被新版本删除。

- `index.html` 返回 `Cache-Control: no-cache`，带 hash 的资源长期缓存。
- 监听 `vite:preloadError`（Vite 4.4+）整页刷新一次，并用 `sessionStorage` 记录时间，防止服务真的异常时无限刷新。刷新会丢掉未保存的表单，有编辑内容时改为提示。
- 部署时保留上一版本的静态资源一段时间更稳妥。

## 分包与压缩

先用 `rollup-plugin-visualizer` 看体积构成，再决定怎么拆。多数情况路由懒加载和按需引入组件库就够了。常见的体积来源：整包引入图标或 lodash、全部语言包、编辑器和图表进了首屏。

Vite 8 改用 Rolldown，配置与旧版不同：

```ts
// Vite 8+：rollupOptions 是废弃别名，manualChunks 不再支持对象写法
import { defineConfig } from 'vite'

export default defineConfig({
  build: {
    rolldownOptions: {
      output: {
        codeSplitting: {
          groups: [
            { name: 'vue-vendor', test: /node_modules[\\/](vue|@vue|vue-router|pinia)[\\/]/ },
            { name: 'element-plus', test: /node_modules[\\/]element-plus[\\/]/ },
          ],
        },
      },
    },
  },
})
```

```ts
// Vite 7 及以下
import { defineConfig } from 'vite'

export default defineConfig({
  build: {
    rollupOptions: {
      output: {
        manualChunks: {
          'vue-vendor': ['vue', 'vue-router', 'pinia'],
          'element-plus': ['element-plus'],
        },
      },
    },
  },
})
```

- 不要为了去掉日志换成 `minify: 'terser'`：需要额外安装且更慢。`drop_console: true` 还会连 `console.error` 一起删掉，线上没有排错信息。用 lint 规则禁止提交 `console.log` 更合适。
- 生产环境不公开 sourcemap，需要时用 `sourcemap: 'hidden'` 并只上传到错误监控平台。

## 类型检查与 lint

- `vite build` 不做类型检查，CI 要单独跑 `vue-tsc --build` 或 `tsc --noEmit`。
- 根 `tsconfig.json` 只有 `references` 时，`--noEmit` 检查 0 个文件并返回成功，必须用 `--build`。怀疑没生效时，故意写一处类型错误验证。
- TypeScript 6 的 `types` 默认是空数组，不再自动包含所有 `@types/*`。升级后全局类型丢失时显式列出。
- `toSorted`、`toReversed` 需要 `lib` 为 ES2023 以上，还要看目标浏览器。
- 建议开启 `strict` 和 `noUncheckedIndexedAccess`，后者让 `list[0]` 带上 `undefined`。
- lint 用项目已有的 ESLint、Prettier 或 oxlint 配置。`lint` 脚本常带 `--fix`，会改动无关文件，提交前看 diff。
- 不为了通过检查加 `@ts-ignore`、`eslint-disable`。确有必要时用 `@ts-expect-error` 并写明原因。

## 依赖

- 按锁文件判断包管理器（`pnpm-lock.yaml`、`package-lock.json`、`yarn.lock`），不混用。
- 新增依赖前先看项目是否已有同类库。日期用 dayjs 的项目不再引入 moment。
- 本地 link 组件包时出现 `inject` 失效、`useRoute()` 为 `undefined`，多是装了两份 Vue，用 `resolve.dedupe` 收敛。
