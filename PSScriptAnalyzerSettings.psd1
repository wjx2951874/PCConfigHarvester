# PSScriptAnalyzer 规则配置
#
# 只排除「本项目有意为之」的规则，每条都写清楚为什么。
# 新增排除项必须有理由，否则就是在掩盖缺陷。

@{
    Severity = @('Error', 'Warning')

    ExcludeRules = @(
        # 返回值是「行集合」而不是单个对象，用复数更贴近调用方语义。
        # 例：Get-ServiceRows 返回一堆行，改成 Get-ServiceRow 会误导。
        'PSUseSingularNouns'

        # 这是命令行工具，人要看进度和结果。日志另走 Write-Log 落文件，
        # 两者互相不替代。
        'PSAvoidUsingWriteHost'

        # 采集器的核心设计是「任何单点失败都只记录、不中断整体」。
        # 某些尽力而为的取值拿不到就算了，空 catch 是有意的降级路径，
        # 关键路径上的失败都走 Add-HarvestError / Add-HarvestWarning。
        'PSAvoidUsingEmptyCatchBlock'

        # 这些函数只读写本机文件和数据，不改变系统状态，不需要 ShouldProcess。
        'PSUseShouldProcessForStateChangingFunctions'

        # COS 的 HMAC-SHA1 签名必须拿到明文字节才能算。SecureString 无法直接
        # 参与加密运算，转回来只会多一层假安全，还要依赖 DPAPI 或明文转换。
        # 真正的防护是：密钥不进仓库（.gitignore 已排除 cos.txt）、不进日志、
        # 优先从持久盘文件读而不是写进 config.json。
        'PSAvoidUsingPlainTextForPassword'
    )
}