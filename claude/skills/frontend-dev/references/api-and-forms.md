# 请求、列表与表单

示例用 Element Plus，请求函数和类型名是示意，套用时换成项目已有的封装。

## 请求封装

项目已有封装就用已有的。新写时把业务码判断、错误提示和泛型放在一个函数里，调用方只拿到业务数据：

```ts
import axios, { type AxiosRequestConfig } from 'axios'

interface ApiResponse<T> {
  code: number
  message: string
  data: T
}

/** 业务失败：HTTP 成功但业务码不是成功码。保留 code，调用方才能按码分支 */
export class ApiError extends Error {
  readonly code: number
  constructor(code: number, message: string) {
    super(message)
    this.code = code
  }
}

interface RequestConfig extends AxiosRequestConfig {
  /** 调用方自己处理失败时设为 true，避免重复提示 */
  silent?: boolean
}

// 成功码以项目后端约定为准，常见 0 或 200
const SUCCESS_CODE = 0
export const http = axios.create({ baseURL: '/api', timeout: 15_000 })
// 接到项目的消息组件，如 ElMessage.error
export const notifier = { error: (_text: string) => {} }

function toUserMessage(error: unknown): string {
  if (error instanceof ApiError) return error.message || '操作失败'
  if (!axios.isAxiosError(error)) return '操作失败，请稍后重试'
  if (error.response?.status === 403) return '没有操作权限'
  return error.response ? '服务异常，请稍后重试' : '网络异常，请检查网络后重试'
}

export async function request<T>(config: RequestConfig): Promise<T> {
  try {
    const { data: body } = await http.request<ApiResponse<T>>(config)
    if (body.code !== SUCCESS_CODE) throw new ApiError(body.code, body.message)
    return body.data
  } catch (error) {
    // 主动取消不是失败，不提示；其余错误提示后继续抛出，调用方不会误走成功分支
    if (!axios.isCancel(error) && !config.silent) notifier.error(toUserMessage(error))
    throw error
  }
}
```

- 不要只写 `if (res.code === 200) { ... }` 而没有 else：失败时页面没有任何反应。
- 拦截器里直接 `return data`，axios 的类型仍是 `AxiosResponse`，调用处只好到处 `as`。用上面的包装函数保证类型与实际一致。
- 需要按业务码分支时比较 `error.code`，不比较文案，文案会改、会翻译。只想自己处理某一个码时，不要把整个请求设成静默，否则同一接口的其他错误也没有提示。
- `catch` 到的是 `unknown`，先判断 `instanceof Error` 再取 `message`。
- **令牌过期**：并发请求同时收到 401 时共用同一个刷新 Promise，只刷新一次；重放加标记，避免无限循环。只有刷新本身被拒绝才登出，重放后的业务错误或断网不能当成会话失效。
- **下载**：单独放开超时。`responseType: 'blob'` 时，后端返回的错误 JSON 也会变成 Blob，先看 `content-type` 再决定保存还是解析报错。大数据量导出见 streaming-export-safety。
- **上传预览**：用 `URL.createObjectURL(file)`，替换图片和卸载时 `revokeObjectURL`。上传接口的不同成功路径（普通上传、秒传命中）要回填同一组字段。
- **缓存**：GET 结果的内存缓存要有有效期、数量上限，登出时清空，否则换账号会看到上一个人的数据。

## 只认最后一次请求

需要 Vue 3.2+。一个 `AbortSignal` 同时解决中断旧请求、丢弃晚到结果和卸载清理：

```ts
import { onScopeDispose } from 'vue'

/** 只认最后一次请求：再次调用 next 会中断上一次，组件卸载时一并中断 */
export function useLatest() {
  let controller: AbortController | undefined

  function abort() {
    controller?.abort()
  }

  function next(): AbortSignal {
    abort()
    controller = new AbortController()
    return controller.signal
  }

  onScopeDispose(abort)
  return { next, abort }
}
```

请求库不支持 `signal` 时同样有效，因为写入前会检查 `signal.aborted`。取消只是不再等待响应，后端可能已经执行，所以写操作不能靠取消来撤回。

在 `watch` 里直接取数时用回调的第三个参数清理，它在 `await` 前后都能用；`onWatcherCleanup`（Vue 3.5+）只能在第一个 `await` 之前调用。

## 列表页

关键点是只有一个取数入口：条件整体替换，`watch` 负责请求。这样同一轮里改条数又改页码只请求一次，输入框里还没点查询的内容也不会被翻页带出去。

```vue
<script setup lang="ts">
import { ref, shallowRef, watch } from 'vue'
import { ElButton, ElEmpty, ElInput, ElPagination, ElResult, ElTable, ElTableColumn, vLoading } from 'element-plus'
import { fetchOrderPage, isForbidden } from './api'
import type { OrderQuery } from './order'
import { useLatest } from './useLatest'

type Row = Awaited<ReturnType<typeof fetchOrderPage>>['list'][number]

const { next } = useLatest()

// 输入框里的草稿，点查询后才进入 query
const keyword = ref('')
// 已生效的条件：每次整体替换，下面的 watch 是唯一的取数入口
const query = shallowRef<OrderQuery>({ keyword: '', page: 1, size: 20 })

const rows = shallowRef<Row[]>([])
const total = ref(0)
const loading = ref(false)
const failure = ref<'forbidden' | 'error' | null>(null)

function patchQuery(patch: Partial<OrderQuery> = {}) {
  query.value = { ...query.value, ...patch }
}

watch(
  query,
  async (current) => {
    const signal = next()
    loading.value = true
    try {
      const result = await fetchOrderPage(current, signal)
      if (signal.aborted) return
      rows.value = result.list
      total.value = result.total
      failure.value = null
    } catch (error) {
      if (signal.aborted) return
      rows.value = []
      failure.value = isForbidden(error) ? 'forbidden' : 'error'
    } finally {
      // 过期请求不能关掉新请求的加载态
      if (!signal.aborted) loading.value = false
    }
  },
  { immediate: true },
)
</script>

<template>
  <form @submit.prevent="patchQuery({ keyword: keyword.trim(), page: 1 })">
    <el-input v-model="keyword" aria-label="订单号" placeholder="订单号" clearable />
    <el-button native-type="submit" type="primary">查询</el-button>
  </form>

  <el-result v-if="failure === 'forbidden'" icon="warning" title="没有查看订单的权限" />
  <el-result v-else-if="failure === 'error'" icon="error" title="订单加载失败">
    <template #extra>
      <el-button @click="patchQuery()">重试</el-button>
    </template>
  </el-result>
  <template v-else>
    <el-table v-loading="loading" :data="rows" row-key="id">
      <el-table-column prop="receiver" label="收货人" />
      <template #empty>
        <el-empty v-if="!loading" :description="query.keyword ? '没有符合条件的订单' : '暂无订单'" />
      </template>
    </el-table>
    <el-pagination
      layout="total, sizes, prev, pager, next"
      :total="total"
      :current-page="query.page"
      :page-size="query.size"
      @update:current-page="(page: number) => patchQuery({ page })"
      @update:page-size="(size: number) => patchQuery({ size, page: 1 })"
    />
  </template>
</template>
```

- `OrderQuery` 是 `{ keyword: string; page: number; size: number }`。`isForbidden` 判断 403；失败已在页面内展示，请求要设 `silent`，避免再弹一次提示。
- 切换条件和每页条数都要回到第 1 页。
- 删除末页最后一条后，`total` 变小，分页组件会发出新的页码，走同一入口自动重取。
- `total` 可能因后端把 Long 序列化成字符串而是 `'120'`，在 api 层转成 number。
- 搜索框边输边查时加防抖（如 VueUse 的 `useDebounceFn`，300ms 左右，经验值），竞态处理照样要有。中文输入法组字期间不要触发查询。
- 服务端分页的列表不能只对当前页做前端排序，用户会以为是全量排序。

## 编辑弹窗

示例用到 `defineModel`（3.4+）和 `useTemplateRef`（3.5+），旧版本改成 props 加 emit、同名的 `ref(null)`。

```ts
export type OrderStatus = 'PENDING' | 'PAID' | 'CLOSED'
type Tone = 'primary' | 'success' | 'info' | 'warning' | 'danger'
interface StatusMeta {
  label: string
  tone: Tone
}

// 少写一个状态就编译报错
const ORDER_STATUS: Record<OrderStatus, StatusMeta> = {
  PENDING: { label: '待付款', tone: 'warning' },
  PAID: { label: '已付款', tone: 'success' },
  CLOSED: { label: '已关闭', tone: 'info' },
}

/** 入参放宽成 string：后端先上线新状态时，页面显示原始码而不是崩溃 */
export function statusMeta(code: string): StatusMeta {
  const known: Partial<Record<string, StatusMeta>> = ORDER_STATUS
  return known[code] ?? { label: code, tone: 'info' }
}

export interface OrderDetail {
  id: string
  version: number
  receiver: string
  remark: string | null
  /** 界面不展示，但更新接口要求原样带回 */
  sourceCode: string | null
}

export interface OrderForm {
  receiver: string
  remark: string
}

/** 更新接口按整体覆盖处理，所以字段全部必填、可空的写 null，不写成可选 */
export interface OrderSaveParam {
  id: string
  version: number
  receiver: string
  remark: string | null
  sourceCode: string | null
}

export const emptyForm = (): OrderForm => ({ receiver: '', remark: '' })

export const toForm = (detail: OrderDetail): OrderForm => ({
  receiver: detail.receiver,
  remark: detail.remark ?? '',
})

export const toSaveParam = (detail: OrderDetail, form: OrderForm): OrderSaveParam => ({
  id: detail.id,
  version: detail.version,
  sourceCode: detail.sourceCode,
  receiver: form.receiver.trim(),
  remark: form.remark.trim() || null,
})
```

```vue
<script setup lang="ts">
import { ref, shallowRef, useTemplateRef, watch } from 'vue'
import { ElButton, ElDialog, ElForm, ElFormItem, ElInput, ElMessage, vLoading } from 'element-plus'
import type { FormInstance, FormRules } from 'element-plus'
import { fetchOrder, updateOrder } from './api'
import { emptyForm, toForm, toSaveParam, type OrderDetail, type OrderForm } from './order'
import { useLatest } from './useLatest'

const props = defineProps<{ orderId: string }>()
const visible = defineModel<boolean>({ required: true })
const emit = defineEmits<{ saved: [] }>()

const { next, abort } = useLatest()
const formRef = useTemplateRef<FormInstance>('formRef')
const form = ref<OrderForm>(emptyForm())
// null 表示还没取到详情，此时不允许保存
const detail = shallowRef<OrderDetail | null>(null)
const saving = ref(false)

const rules: FormRules<OrderForm> = {
  receiver: [{ required: true, whitespace: true, message: '请输入收货人', trigger: 'blur' }],
}

watch(
  visible,
  async (open) => {
    abort()
    detail.value = null
    form.value = emptyForm()
    if (!open) return
    const signal = next()
    try {
      const result = await fetchOrder(props.orderId, signal)
      if (signal.aborted) return
      detail.value = result
      form.value = toForm(result)
    } catch {
      // 失败原因由请求拦截器提示；不留一个空表单给用户保存
      if (!signal.aborted) visible.value = false
    }
  },
  { immediate: true },
)

async function save() {
  if (!detail.value || saving.value) return
  // 先上锁再校验：校验是异步的，放在后面仍可能连点两次
  saving.value = true
  try {
    const valid = await formRef.value?.validate().catch(() => false)
    if (!valid) return
    await updateOrder(toSaveParam(detail.value, form.value))
    ElMessage.success('已保存')
    visible.value = false
    emit('saved')
  } catch {
    // 失败原因由请求拦截器提示；弹窗保持打开，用户输入不丢
  } finally {
    saving.value = false
  }
}
</script>

<template>
  <el-dialog
    v-model="visible"
    title="编辑订单"
    destroy-on-close
    :close-on-click-modal="false"
    :before-close="(done: () => void) => !saving && done()"
  >
    <el-form ref="formRef" v-loading="!detail" :model="form" :rules="rules" @submit.prevent="save">
      <el-form-item label="收货人" prop="receiver">
        <el-input v-model="form.receiver" maxlength="32" />
      </el-form-item>
      <el-form-item label="备注" prop="remark">
        <el-input v-model="form.remark" type="textarea" maxlength="200" show-word-limit />
      </el-form-item>
    </el-form>
    <template #footer>
      <el-button :disabled="saving" @click="visible = false">取消</el-button>
      <el-button type="primary" :loading="saving" :disabled="!detail" @click="save">保存</el-button>
    </template>
  </el-dialog>
</template>
```

- 每次打开先清空上一次的数据，再取详情。只加遮罩不够，确认按钮仍能点。
- 列表行数据通常比详情字段少，不要直接拿行数据当表单初值提交。
- 从行数据复制表单要断开引用，否则没点保存列表就变了。`structuredClone` 不能克隆 Vue 代理，会抛 `DataCloneError`，先 `toRaw`；`toRaw` 只解一层，`{ ...obj }` 之后内层仍是代理。
- 脱敏字段（口令、手机号）回显的是掩码，不能把 `******` 当新值提交。按接口约定，未修改时传空或不传。
- 有未保存修改时，关闭弹窗和离开路由都要确认；保存成功后重置比较基线。

## 权限分配等「整组覆盖」的保存

勾选集合整体提交时，任何一次加载失败都会变成「提交空集合，等于全部撤销」。记录当前数据属于哪个对象，加载完整且对象一致时才允许保存。

## 日志与错误边界

页面级未捕获错误用 `app.config.errorHandler`（Vue）或 Error Boundary（React）兜底上报。`.catch(() => {})` 只用于确实可以忽略的失败，并用注释说明原因。
