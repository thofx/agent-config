# 前端轮询实现

何时读：要写或修改任务进度轮询时。项目已有公共轮询封装时优先复用。

约定：`fetchTask(id)` 返回任务状态，类型如下。

```typescript
export interface TaskInfo {
  status: 'PENDING' | 'RUNNING' | 'SUCCESS' | 'FAILED' | 'CANCELLED'
  processed: number
  total: number | null
  errorMessage: string | null
}
```

## 与框架无关的核心

```typescript
import type { TaskInfo } from './types'

const TERMINAL = new Set<TaskInfo['status']>(['SUCCESS', 'FAILED', 'CANCELLED'])
const MIN_DELAY = 1500
const MAX_DELAY = 10_000
const MAX_ERRORS = 5

export interface PollOptions {
  fetchTask: () => Promise<TaskInfo>
  onUpdate: (task: TaskInfo) => void
  // 连续失败达到上限，或 isFatal 判定为不必重试的错误
  onError: (error: unknown) => void
  // 例如任务不存在、无权限
  isFatal?: (error: unknown) => boolean
}

/** 开始轮询，返回停止函数 */
export function pollTask(options: PollOptions): () => void {
  let timer: ReturnType<typeof setTimeout> | undefined
  let stopped = false
  let inFlight = false
  let delay = MIN_DELAY
  let errors = 0

  const stop = () => {
    stopped = true
    clearTimeout(timer)
    document.removeEventListener('visibilitychange', onVisibilityChange)
  }

  const tick = async () => {
    if (stopped || inFlight || document.hidden) return
    inFlight = true
    try {
      const task = await options.fetchTask()
      // 停止之后才返回的响应直接丢弃
      if (stopped) return
      errors = 0
      if (TERMINAL.has(task.status)) stop()
      options.onUpdate(task)
    } catch (error) {
      if (stopped) return
      errors += 1
      if (errors >= MAX_ERRORS || options.isFatal?.(error)) {
        stop()
        options.onError(error)
      }
    } finally {
      inFlight = false
    }
    if (!stopped) {
      timer = setTimeout(tick, delay)
      delay = Math.min(delay * 1.5, MAX_DELAY)
    }
  }

  function onVisibilityChange() {
    if (document.hidden) return
    // 回到页面立即查一次，并恢复较短的间隔
    clearTimeout(timer)
    delay = MIN_DELAY
    void tick()
  }

  document.addEventListener('visibilitychange', onVisibilityChange)
  void tick()
  return stop
}
```

- 页面隐藏时 `tick` 直接返回，不再排下一次；重新可见时由事件重新启动。
- 轮询请求要跳过全局错误提示，否则断网时每次失败都弹一条。

## Vue 3

```typescript
import { onScopeDispose, ref, shallowRef, watch, type Ref } from 'vue'
import { pollTask } from './pollTask'
import type { TaskInfo } from './types'

export function useTaskPolling(taskId: Ref<string | null>, fetchTask: (id: string) => Promise<TaskInfo>) {
  const task = shallowRef<TaskInfo | null>(null)
  const error = ref<unknown>(null)
  let stop: (() => void) | undefined

  watch(
    taskId,
    (id) => {
      // 切换任务先停掉上一个，保证只有一套轮询
      stop?.()
      stop = undefined
      task.value = null
      error.value = null
      if (!id) return
      stop = pollTask({
        fetchTask: () => fetchTask(id),
        onUpdate: (t) => (task.value = t),
        onError: (e) => (error.value = e),
      })
    },
    { immediate: true },
  )

  onScopeDispose(() => stop?.())
  return { task, error }
}
```

被 `<KeepAlive>` 缓存的页面切走时不会卸载，要在 `onDeactivated` 里停止、`onActivated` 里恢复，例如把 `taskId` 置空再还原。

## React

```tsx
import { useEffect, useState } from 'react'
import { pollTask } from './pollTask'
import type { TaskInfo } from './types'

// fetchTask 要引用稳定（模块级函数或 useCallback），否则每次渲染都会重启轮询
export function useTaskPolling(taskId: string | null, fetchTask: (id: string) => Promise<TaskInfo>) {
  const [task, setTask] = useState<TaskInfo | null>(null)
  const [error, setError] = useState<unknown>(null)

  useEffect(() => {
    setTask(null)
    setError(null)
    if (!taskId) return
    return pollTask({
      fetchTask: () => fetchTask(taskId),
      onUpdate: setTask,
      onError: setError,
    })
  }, [taskId, fetchTask])

  return { task, error }
}
```

依赖里只放 `taskId`，不放 `task.status`。把状态放进依赖会在每次变化时重建定时器。

## 进入页面自动接续

挂载时查一次「我当前的任务」，有未结束的就把它的 ID 赋给 `taskId`，后续全部由上面的轮询接管。不要在挂载逻辑里另写一套轮询。
