import 'dart:async';

import 'package:flutter/material.dart';

import '../models/models.dart';
import '../services/source_router.dart';
import '../services/store.dart';
import '../services/tvbox.dart';
import 'detail_page.dart';

/// 聚合搜索：跨全部已启用订阅的站点搜片名，结果按站点分组陆续出。
///
/// 并发策略：CMS 站点走 HTTP 可并发；爬虫源（drpy/py/HG/iDuanju/WeBox）
/// 共用 JS 重放桥 / py 单实例，串行跑，避免互相打架。
/// 每站 15 秒超时，失败/无结果不打扰，只在顶部计数里体现；可随时取消。
class SearchPage extends StatefulWidget {
  const SearchPage({super.key});

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SiteResult {
  final String subName;
  final Site site;
  final List<Vod> vods;
  const _SiteResult(this.subName, this.site, this.vods);
}

class _SearchPageState extends State<SearchPage> {
  final _ctl = TextEditingController();
  List<String> _history = [];
  List<_SiteResult> _results = [];
  bool _searching = false;
  int _total = 0;
  int _done = 0;
  int _failed = 0;
  int _runId = 0; // 取消/新搜索时递增，旧任务结果直接丢弃
  String _keyword = '';

  @override
  void initState() {
    super.initState();
    Store.loadSearchHistory().then((h) {
      if (mounted) setState(() => _history = h);
    });
  }

  @override
  void dispose() {
    _runId++;
    _ctl.dispose();
    super.dispose();
  }

  Future<void> _search(String raw) async {
    final keyword = raw.trim();
    if (keyword.isEmpty) return;
    final run = ++_runId;
    await Store.addSearchHistory(keyword);
    final history = await Store.loadSearchHistory();
    if (!mounted || run != _runId) return;
    setState(() {
      _keyword = keyword;
      _history = history;
      _results = [];
      _searching = true;
      _total = 0;
      _done = 0;
      _failed = 0;
    });

    // 收集全部已启用订阅里可搜索、未禁用的站点。
    final subs = (await Store.loadSubscriptions())
        .where((s) => s.enabled)
        .toList();
    final prefs = await Store.loadSitePrefs();
    final targets = <(String, Site)>[]; // (订阅名, 站点)
    for (final sub in subs) {
      if (run != _runId) return;
      try {
        final sites = await TvBox.fetchSites(sub.url)
            .timeout(const Duration(seconds: 20));
        for (final site in sites) {
          if (!site.searchable) continue;
          final pref = prefs[Store.sitePrefKey(sub.url, site)];
          if (pref != null && !pref.enabled) continue;
          targets.add((sub.name, site));
        }
      } catch (_) {
        // 订阅拉取失败跳过，不阻断其他订阅
      }
    }
    if (!mounted || run != _runId) return;
    setState(() => _total = targets.length);
    if (targets.isEmpty) {
      setState(() => _searching = false);
      return;
    }

    Future<void> searchOne((String, Site) t) async {
      final (subName, site) = t;
      try {
        final spider = spiderFor(site); // csp_ jar 在此抛错，计失败
        final vods = await (spider != null
                ? spider.search(keyword)
                : TvBox.search(site, keyword))
            .timeout(const Duration(seconds: 15));
        if (!mounted || run != _runId) return;
        setState(() {
          _done++;
          if (vods.isNotEmpty) {
            _results = [..._results, _SiteResult(subName, site, vods)];
          }
        });
      } catch (_) {
        if (!mounted || run != _runId) return;
        setState(() {
          _done++;
          _failed++;
        });
      }
    }

    // CMS 并发池（4 路）+ 爬虫串行队列，两路同时推进。
    final cms = targets.where((t) => t.$2.type == 1 || t.$2.type == 0).toList();
    final spiders = targets.where((t) => !(t.$2.type == 1 || t.$2.type == 0)).toList();
    var cmsIdx = 0;
    Future<void> cmsWorker() async {
      while (cmsIdx < cms.length && run == _runId) {
        await searchOne(cms[cmsIdx++]);
      }
    }

    Future<void> spiderWorker() async {
      for (final t in spiders) {
        if (run != _runId) return;
        await searchOne(t);
      }
    }

    await Future.wait([
      for (var i = 0; i < 4; i++) cmsWorker(),
      spiderWorker(),
    ]);
    if (!mounted || run != _runId) return;
    setState(() => _searching = false);
  }

  void _cancel() {
    _runId++;
    setState(() => _searching = false);
  }

  @override
  Widget build(BuildContext context) {
    final hitCount =
        _results.fold<int>(0, (sum, r) => sum + r.vods.length);
    return Scaffold(
      appBar: AppBar(
        title: const Text('聚合搜索'),
        actions: [
          if (_searching)
            TextButton(onPressed: _cancel, child: const Text('取消')),
        ],
      ),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: TextField(
              controller: _ctl,
              autofocus: true,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                hintText: '跨全部订阅搜片名',
                prefixIcon: const Icon(Icons.search),
                suffixIcon: IconButton(
                  icon: const Icon(Icons.arrow_forward),
                  onPressed: () => _search(_ctl.text),
                ),
                border: const OutlineInputBorder(),
              ),
              onSubmitted: _search,
            ),
          ),
          if (_history.isNotEmpty && _keyword.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Text('搜索历史'),
                      const Spacer(),
                      TextButton(
                        onPressed: () async {
                          await Store.clearSearchHistory();
                          if (mounted) setState(() => _history = []);
                        },
                        child: const Text('清空'),
                      ),
                    ],
                  ),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      for (final k in _history)
                        InputChip(
                          label: Text(k),
                          onPressed: () {
                            _ctl.text = k;
                            _search(k);
                          },
                          onDeleted: () async {
                            await Store.removeSearchHistory(k);
                            if (mounted) {
                              setState(() => _history.remove(k));
                            }
                          },
                        ),
                    ],
                  ),
                ],
              ),
            ),
          if (_searching || _total > 0)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(_searching
                      ? '正在搜索「$_keyword」… $_done/$_total 站'
                      : '「$_keyword」共 $hitCount 条（${_results.length} 站有结果，$_failed 站失败/超时）'),
                  const SizedBox(height: 6),
                  LinearProgressIndicator(
                    value: _total == 0 ? null : _done / _total,
                  ),
                ],
              ),
            ),
          Expanded(
            child: _results.isEmpty
                ? Center(
                    child: Text(_searching
                        ? '搜索中…'
                        : _keyword.isEmpty
                            ? '输入片名，跨全部订阅一起搜'
                            : '没有搜到，换个关键词或检查订阅是否启用'),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.all(12),
                    itemCount: _results.length,
                    itemBuilder: (ctx, i) {
                      final r = _results[i];
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            child: Text(
                              '${r.site.name} · ${r.subName}（${r.vods.length}）',
                              style: Theme.of(context).textTheme.titleSmall,
                            ),
                          ),
                          GridView.builder(
                            shrinkWrap: true,
                            physics: const NeverScrollableScrollPhysics(),
                            gridDelegate:
                                const SliverGridDelegateWithMaxCrossAxisExtent(
                              maxCrossAxisExtent: 140,
                              childAspectRatio: 0.58,
                              crossAxisSpacing: 10,
                              mainAxisSpacing: 10,
                            ),
                            itemCount: r.vods.length,
                            itemBuilder: (ctx, j) {
                              final vod = r.vods[j];
                              return InkWell(
                                onTap: () => Navigator.push(
                                  context,
                                  MaterialPageRoute(
                                    builder: (_) =>
                                        DetailPage(site: r.site, vod: vod),
                                  ),
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Expanded(
                                      child: ClipRRect(
                                        borderRadius: BorderRadius.circular(8),
                                        child: vod.pic.isEmpty
                                            ? Container(
                                                color: Colors.white10,
                                                width: double.infinity,
                                                child: const Icon(Icons.movie),
                                              )
                                            : Image.network(
                                                vod.pic,
                                                width: double.infinity,
                                                fit: BoxFit.cover,
                                                errorBuilder: (_, __, ___) =>
                                                    Container(
                                                  color: Colors.white10,
                                                  width: double.infinity,
                                                  child:
                                                      const Icon(Icons.movie),
                                                ),
                                              ),
                                      ),
                                    ),
                                    const SizedBox(height: 4),
                                    Text(vod.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis),
                                    Text(vod.remarks,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall),
                                  ],
                                ),
                              );
                            },
                          ),
                        ],
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
