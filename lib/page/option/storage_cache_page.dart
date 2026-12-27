import 'package:flutter/cupertino.dart';

import 'package:celechron/design/app_notification.dart';
import 'package:celechron/design/components/ael_components.dart';
import 'package:celechron/design/icons/ael_icons.dart';
import 'package:celechron/design/native_bar_spacer.dart';
import 'package:celechron/design/theme/ael_theme.dart';
import 'package:celechron/design/tokens/ael_tokens.dart';
import 'package:celechron/services/storage_cache_service.dart';

class StorageCachePage extends StatefulWidget {
  const StorageCachePage({super.key});

  @override
  State<StorageCachePage> createState() => _StorageCachePageState();
}

class _StorageCachePageState extends State<StorageCachePage> {
  StorageCacheBreakdown? _breakdown;
  bool _loading = true;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _reload();
  }

  Future<void> _reload() async {
    setState(() => _loading = true);
    final res = await StorageCacheService.instance.inspect();
    if (!mounted) return;
    setState(() {
      _breakdown = res;
      _loading = false;
    });
  }

  Future<void> _clearSingle(StorageCacheEntry entry) async {
    if (_busy) return;
    final confirmed = await showAelConfirmDialog(
      context: context,
      title: '清理${entry.title}',
      message: '将清理约 ${StorageCacheService.formatBytes(entry.bytes)}（${entry.itemCount} 项），不会影响账号登录态、课表、成绩、任务与已保存到下载目录的原文件。',
      confirmLabel: '清理',
      isDestructive: true,
    );
    if (!confirmed || !mounted) return;

    setState(() => _busy = true);
    final freed = await StorageCacheService.instance.clearCategory(
      entry.category,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    AppNotification.success(
      '清理完成',
      '已释放 ${StorageCacheService.formatBytes(freed)} 缓存空间',
    );
    await _reload();
  }

  Future<void> _clearAll() async {
    final total = _breakdown?.totalBytes ?? 0;
    if (_busy || total <= 0) return;
    final confirmed = await showAelConfirmDialog(
      context: context,
      title: '一键清理全部缓存',
      message: '将释放约 ${StorageCacheService.formatBytes(total)} 可回收缓存空间。\n\n不会清除账号登录态、课表、成绩、自定义任务与已保存到下载目录的课件原文件。',
      confirmLabel: '全部清理',
      isDestructive: true,
    );
    if (!confirmed || !mounted) return;

    setState(() => _busy = true);
    final freed = await StorageCacheService.instance.clearAll();
    if (!mounted) return;
    setState(() => _busy = false);
    AppNotification.success(
      '清理完成',
      '共释放 ${StorageCacheService.formatBytes(freed)} 缓存空间',
    );
    await _reload();
  }

  IconData _iconForCategory(StorageCacheCategory category) {
    return switch (category) {
      StorageCacheCategory.homeworkStaging => AelIcons.upload,
      StorageCacheCategory.shareStore => AelIcons.share,
      StorageCacheCategory.updatePackages => AelIcons.download,
      StorageCacheCategory.mediaAndWebCache => AelIcons.image,
    };
  }

  @override
  Widget build(BuildContext context) {
    final colors = AelTheme.colorsOf(context);
    final breakdown = _breakdown;
    final totalBytes = breakdown?.totalBytes ?? 0;
    final totalCount = breakdown?.totalCount ?? 0;

    return DecoratedBox(
      decoration: BoxDecoration(color: colors.pageBg),
      child: CupertinoPageScaffold(
        backgroundColor: colors.pageBg,
        navigationBar: CupertinoNavigationBar(
          transitionBetweenRoutes: false,
          automaticBackgroundVisibility: false,
          backgroundColor: colors.pageBg,
          border: null,
          leading: AelCircleIconButton(
            icon: AelIcons.back,
            size: 32,
            iconSize: 18,
            elevated: false,
            backgroundColor: colors.tonalTileBg,
            iconColor: colors.textPrimary,
            tooltip: '返回',
            onPressed: () => Navigator.of(context).maybePop(),
          ),
          middle: Text(
            '存储与缓存管理',
            style: TextStyle(
              color: colors.textPrimary,
              fontSize: 17,
              fontWeight: FontWeight.w600,
            ),
          ),
          trailing: AelCircleIconButton(
            icon: AelIcons.refresh,
            size: 32,
            iconSize: 16,
            elevated: false,
            backgroundColor: colors.tonalTileBg,
            iconColor: colors.textPrimary,
            tooltip: '重新统计',
            onPressed: _loading || _busy ? null : _reload,
          ),
        ),
        child: SafeArea(
          bottom: false,
          child: _loading && breakdown == null
              ? const Center(child: CupertinoActivityIndicator(radius: 14))
              : ListView(
                  padding: EdgeInsets.fromLTRB(
                    AelSpacing.pageHorizontal,
                    AelSpacing.sm,
                    AelSpacing.pageHorizontal,
                    MediaQuery.paddingOf(context).bottom + 24,
                  ),
                  children: [
                    AelConstrainedWidth(
                      maxWidth: AelBreakpointSpec.maxDetailWidth,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          AelSectionCard(
                            title: '可回收缓存空间',
                            icon: AelIcons.storage,
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: AelSpacing.xs,
                                  ),
                                  child: Row(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.baseline,
                                    textBaseline: TextBaseline.alphabetic,
                                    children: [
                                      Text(
                                        StorageCacheService.formatBytes(
                                          totalBytes,
                                        ),
                                        style: TextStyle(
                                          color: colors.textPrimary,
                                          fontSize: 32,
                                          fontWeight: FontWeight.w700,
                                          fontFeatures: const [
                                            FontFeature.tabularFigures(),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: AelSpacing.sm),
                                      Text(
                                        '共 $totalCount 项',
                                        style: TextStyle(
                                          color: colors.textSecondary,
                                          fontSize: 13.5,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(height: AelSpacing.sm),
                                AelButton(
                                  expanded: true,
                                  variant: AelButtonVariant.primary,
                                  icon: AelIcons.delete,
                                  label: _busy ? '正在清理...' : '一键清理全部缓存',
                                  onPressed: (_busy || totalBytes <= 0)
                                      ? null
                                      : _clearAll,
                                ),
                                const SizedBox(height: AelSpacing.sm),
                                Text(
                                  '安全说明：清理操作不会删除账号登录态、课表、成绩、自定义任务与已保存到下载目录的课件原文件。',
                                  style: TextStyle(
                                    color: colors.textTertiary,
                                    fontSize: 12.5,
                                    height: 1.4,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(height: AelSpacing.sectionGap),
                          AelSectionCard(
                            title: '分类明细',
                            icon: AelIcons.layers,
                            child: Column(
                              children: [
                                for (
                                  var i = 0;
                                  i < (breakdown?.entries.length ?? 0);
                                  i++
                                ) ...[
                                  if (i > 0) const SizedBox(height: 8),
                                  _buildCategoryRow(
                                    colors,
                                    breakdown!.entries[i],
                                  ),
                                ],
                              ],
                            ),
                          ),
                          const NativeBottomBarSpacer(),
                        ],
                      ),
                    ),
                  ],
                ),
        ),
      ),
    );
  }

  Widget _buildCategoryRow(AelColorTokens colors, StorageCacheEntry entry) {
    final canClear = entry.bytes > 0 && !_busy;
    return AelListRow(
      title: entry.title,
      subtitle: entry.description,
      icon: _iconForCategory(entry.category),
      showChevron: false,
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: [
              Text(
                StorageCacheService.formatBytes(entry.bytes),
                style: TextStyle(
                  color: colors.textPrimary,
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              Text(
                '${entry.itemCount} 项',
                style: TextStyle(
                  color: colors.textTertiary,
                  fontSize: 11.5,
                ),
              ),
            ],
          ),
          const SizedBox(width: AelSpacing.sm),
          AelButton(
            variant: AelButtonVariant.tonal,
            label: '清理',
            onPressed: canClear ? () => _clearSingle(entry) : null,
          ),
        ],
      ),
    );
  }
}
