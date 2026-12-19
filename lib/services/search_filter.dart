import '../models/models.dart';

/// 全局搜索结果筛选/排序（参考 Rex 搜索：类型/年份/评分筛选 +
/// 热度/评分/日期排序）。Vod 没有结构化类型/评分字段：
/// 年份取 vod.year（缺失从标题/备注解析），评分从备注解析
/// （★8.5 / 8.5分，Emby/HG/Rex 源的备注里已有），
/// 类型由调用方按来源分组后用 [filterByType] 过滤。
/// 纯逻辑无 UI，搜索页接线时直接套在结果列表上。
enum SearchSort {
  relevance('相关度'),
  ratingDesc('评分高到低'),
  yearDesc('年份新到旧'),
  yearAsc('年份旧到新'),
  nameAsc('名称');

  final String label;
  const SearchSort(this.label);
}

class SearchFilter {
  /// 评分：★8.5 / 8.5分 / 豆瓣8.5；解析不到返回 null。
  static double? ratingOf(Vod v) {
    final text = '${v.remarks} ${v.name}';
    final m = RegExp(r'[★☆]\s*(\d+(?:\.\d+)?)').firstMatch(text) ??
        RegExp(r'(\d+(?:\.\d+)?)\s*分').firstMatch(text) ??
        RegExp(r'豆瓣\s*(\d+(?:\.\d+)?)').firstMatch(text);
    if (m == null) return null;
    final r = double.tryParse(m.group(1)!);
    if (r == null || r <= 0 || r > 10) return null;
    return r;
  }

  /// 年份：优先 vod.year，其次标题/备注里的 (19|20)xx。
  static int? yearOf(Vod v) {
    final y = int.tryParse((v.year ?? '').trim());
    if (y != null && y >= 1900 && y <= 2100) return y;
    final m = RegExp(r'(19|20)\d{2}').firstMatch('${v.name} ${v.remarks}');
    return m == null ? null : int.tryParse(m.group(0)!);
  }

  /// 结果里实际出现的年份（新到旧），给筛选 chips 用；
  /// 没有年份数据的结果不硬凑选项。
  static List<int> availableYears(List<Vod> list) {
    final years = <int>{
      for (final v in list)
        if (yearOf(v) != null) yearOf(v)!,
    }.toList()
      ..sort((a, b) => b.compareTo(a));
    return years;
  }

  static List<String> availableAreas(List<Vod> list) {
    final areas = <String>{
      for (final v in list)
        if ((v.area ?? '').trim().isNotEmpty) v.area!.trim(),
    }.toList()
      ..sort();
    return areas;
  }

  static bool hasRatingData(List<Vod> list) =>
      list.any((v) => ratingOf(v) != null);

  /// 按年份/地区/最低评分过滤；null 条件不生效。
  /// 无年份/评分数据的条目在对应条件启用时被滤掉
  /// （选了「2024」还混进无年份的会让人以为筛选没生效）。
  static List<Vod> filter(
    List<Vod> list, {
    int? year,
    String? area,
    double? minRating,
  }) {
    return list.where((v) {
      if (year != null && yearOf(v) != year) return false;
      if (area != null && (v.area ?? '').trim() != area) return false;
      if (minRating != null) {
        final r = ratingOf(v);
        if (r == null || r < minRating) return false;
      }
      return true;
    }).toList();
  }

  /// 按类型过滤（类型由调用方定义：影视/音乐/漫画/小说/听书/直播
  /// 或站点分类名）；selected 为空或「全部」时原样返回。
  static List<T> filterByType<T>(
      List<T> list, String Function(T) typeOf, String? selected) {
    if (selected == null || selected.isEmpty || selected == '全部') {
      return list;
    }
    return list.where((e) => typeOf(e) == selected).toList();
  }

  /// 排序：相关度保持源站原序；评分/年份缺失的排最后，
  /// 同值保持原序（稳定排序靠下标兜底）。
  static List<Vod> sort(List<Vod> list, SearchSort sort) {
    if (sort == SearchSort.relevance) return list;
    final indexed = [for (var i = 0; i < list.length; i++) (i, list[i])];
    int byNumDesc(double? a, double? b) {
      if (a == null && b == null) return 0;
      if (a == null) return 1;
      if (b == null) return -1;
      return b.compareTo(a);
    }

    indexed.sort((x, y) {
      final c = switch (sort) {
        SearchSort.ratingDesc => byNumDesc(ratingOf(x.$2), ratingOf(y.$2)),
        SearchSort.yearDesc =>
          byNumDesc(yearOf(x.$2)?.toDouble(), yearOf(y.$2)?.toDouble()),
        SearchSort.yearAsc =>
          byNumDesc(yearOf(y.$2)?.toDouble(), yearOf(x.$2)?.toDouble()),
        SearchSort.nameAsc => x.$2.name.compareTo(y.$2.name),
        SearchSort.relevance => 0,
      };
      return c != 0 ? c : x.$1.compareTo(y.$1);
    });
    return [for (final e in indexed) e.$2];
  }
}
