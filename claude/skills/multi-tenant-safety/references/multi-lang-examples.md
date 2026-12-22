# 功能级授权与前端配合：多语言示例

一到三节配合 SKILL.md 陷阱 6，四、五节是前端部分。目标：后端入口独立校验「当前租户是否启用该功能」，不依赖前端隐藏。

**选择**

| 场景 | 方案 |
|---|---|
| 1~2 个接口 | A：入口直接校验 |
| 3 个以上接口有同样限制 | B：注解 + AOP、中间件工厂、Guard |
| 角色 + 数据范围 + 操作的组合 | 权限框架：Spring Security、Casbin、Cerbos |

共同约定：
- 用功能编码（如 `ADVANCED_REPORT`）授权，不把租户编码写死在代码里。新增一个客户时改配置，不改代码。
- 配置缺失按**未启用**处理。查询配置出错返回 500，不能当成有权限。
- 功能校验通过后，数据查询仍要带租户条件。

## 一、Java：Spring Boot

### 方案 A

```java
@PostMapping("/reports/advanced/export")
public ResponseEntity<byte[]> export(@RequestBody @Valid ExportRequest req) {
    Long tenantId = TenantContext.requireTenantId();
    if (!featureService.isEnabled(tenantId, "ADVANCED_REPORT")) {
        throw new ForbiddenException("当前租户未开通高级报表");
    }
    byte[] file = reportService.export(tenantId, req.getOrderIds());
    return ResponseEntity.ok()
            .header("Content-Disposition", "attachment; filename=report.xlsx")
            .body(file);
}
```

### 方案 B：注解 + AOP

```java
@Target({ElementType.METHOD, ElementType.TYPE})
@Retention(RetentionPolicy.RUNTIME)
public @interface RequireFeature {
    String value();

    String message() default "当前租户未开通此功能";
}

@Aspect
@Component
public class RequireFeatureAspect {

    private final FeatureService featureService;

    public RequireFeatureAspect(FeatureService featureService) {
        this.featureService = featureService;
    }

    @Before("@annotation(feature)")
    public void check(RequireFeature feature) {
        Long tenantId = TenantContext.requireTenantId();
        if (!featureService.isEnabled(tenantId, feature.value())) {
            throw new ForbiddenException(feature.message());
        }
    }
}
```

- `@annotation(...)` 只匹配方法上的注解。要支持标在类上，需另加 `@within(feature)` 切点。
- 切面基于代理，同类内部调用不会触发。注解加在 Controller 方法上最稳妥。
- 需要 `spring-boot-starter-aop` 依赖。缺少时注解静默失效，所以要写一个「未开通返回 403」的测试。

## 二、Go：Gin

### 方案 A

```go
func (h *ReportHandler) Export(c *gin.Context) {
	ctx := c.Request.Context()
	tenantID := middleware.MustTenantID(c)
	enabled, err := h.features.IsEnabled(ctx, tenantID, "ADVANCED_REPORT")
	if err != nil {
		_ = c.Error(err)
		c.AbortWithStatusJSON(http.StatusInternalServerError, gin.H{"code": "INTERNAL", "message": "系统繁忙"})
		return
	}
	if !enabled {
		c.AbortWithStatusJSON(http.StatusForbidden, gin.H{"code": "FEATURE_DISABLED", "message": "当前租户未开通高级报表"})
		return
	}
	// 继续绑定参数并导出，查询仍带 tenantID
}
```

### 方案 B：中间件工厂

```go
type FeatureChecker interface {
	IsEnabled(ctx context.Context, tenantID uint64, feature string) (bool, error)
}

func RequireFeature(features FeatureChecker, feature string) gin.HandlerFunc {
	return func(c *gin.Context) {
		enabled, err := features.IsEnabled(c.Request.Context(), middleware.MustTenantID(c), feature)
		if err != nil {
			_ = c.Error(err)
			c.AbortWithStatusJSON(http.StatusInternalServerError, gin.H{"code": "INTERNAL", "message": "系统繁忙"})
			return
		}
		if !enabled {
			c.AbortWithStatusJSON(http.StatusForbidden, gin.H{"code": "FEATURE_DISABLED", "message": "当前租户未开通此功能"})
			return
		}
		c.Next()
	}
}

// 注册在认证中间件之后
r.POST("/reports/advanced/export", RequireFeature(features, "ADVANCED_REPORT"), handler.Export)
```

只写 `c.JSON` 不调用 `Abort`，后面的 handler 仍会执行。

## 三、TypeScript

### Express

```typescript
export const requireFeature = (feature: string): RequestHandler =>
  async (req, res, next) => {
    try {
      // tenantId 由认证中间件从 token 写入
      const tenantId = res.locals.tenantId as string | undefined;
      if (!tenantId) {
        res.status(401).json({ code: 'UNAUTHORIZED', message: '请先登录' });
        return;
      }
      if (!(await featureService.isEnabled(tenantId, feature))) {
        res.status(403).json({ code: 'FEATURE_DISABLED', message: '当前租户未开通此功能' });
        return;
      }
      next();
    } catch (err) {
      next(err);
    }
  };

router.post('/reports/advanced/export', requireFeature('ADVANCED_REPORT'), exportHandler);
```

Express 4 不会捕获 async 中间件的异常，必须自己 `try/catch` 后调 `next(err)`。只有 1~2 个接口时，把判断直接写在 handler 开头。

### NestJS：Guard + Decorator

```typescript
export const FEATURE_KEY = 'require-feature';
export const RequireFeature = (feature: string) => SetMetadata(FEATURE_KEY, feature);

@Injectable()
export class FeatureGuard implements CanActivate {
  constructor(
    private readonly reflector: Reflector,
    private readonly features: FeatureService,
  ) {}

  async canActivate(ctx: ExecutionContext): Promise<boolean> {
    // 同时读方法和类上的注解，方法优先
    const feature = this.reflector.getAllAndOverride<string>(FEATURE_KEY, [
      ctx.getHandler(),
      ctx.getClass(),
    ]);
    if (!feature) {
      return true;
    }
    const { tenantId } = ctx.switchToHttp().getRequest();
    if (!tenantId || !(await this.features.isEnabled(tenantId, feature))) {
      throw new ForbiddenException('当前租户未开通此功能');
    }
    return true;
  }
}

@Controller('reports')
@UseGuards(AuthGuard, FeatureGuard)
export class ReportController {
  @Post('advanced/export')
  @RequireFeature('ADVANCED_REPORT')
  export(@Body() req: ExportRequest) {
    return this.reportService.export(req);
  }
}
```

## 四、前端 403 处理

```typescript
request.interceptors.response.use(
  (response) => response,
  (error) => {
    const status = error.response?.status;
    const { code, message } = error.response?.data ?? {};
    if (status === 401 || (status === 403 && code === 'TENANT_MISMATCH')) {
      clearAuth();
      showError(status === 401 ? '登录已过期，请重新登录' : '登录状态异常，请重新登录');
      redirectToLogin();
    } else if (status === 403) {
      // 只是没有权限，不清登录态
      showError(message || '没有权限执行此操作');
    }
    return Promise.reject(error);
  },
);
```

下载接口的 `responseType` 是 `blob` 时，错误响应体也是 Blob，要先 `await data.text()` 再解析出 `code`。

## 五、租户下拉选择

```vue
<!-- Vue 3 + Element Plus -->
<el-select v-model="form.tenantId" filterable placeholder="请选择租户" @change="onTenantChange">
  <el-option
    v-for="t in tenants"
    :key="t.id"
    :label="`${t.name} / ${t.code}`"
    :value="t.id"
  />
</el-select>
```

```tsx
// React + antd
<Select
  showSearch
  optionFilterProp="label"
  placeholder="请选择租户"
  options={tenants.map((t) => ({ value: t.id, label: `${t.name} / ${t.code}` }))}
  onChange={(id) => {
    form.setFieldsValue({
      tenantId: id,
      tenantCode: tenants.find((t) => t.id === id)?.code,
    });
  }}
/>
```

ID 超过 `Number.MAX_SAFE_INTEGER`（雪花 ID）时，前后端都用字符串传递，否则末几位会变，选中的就是别的租户。
