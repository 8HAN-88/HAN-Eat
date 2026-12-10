// Новый экран ленты с постами из API
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import '../../../core/network/feed_connectivity.dart';
import '../../../core/network/feed_load_helper.dart';
import '../../../models/post_model.dart';
import '../../../models/post_types.dart';
import '../../../services/api_reachability_service.dart';
import '../../../services/feed_api_cache.dart';
import '../../../services/feed_analytics_service.dart';
import '../../../services/feed_service.dart';
import '../../../services/user_realtime_service.dart';
import 'new_post_card.dart';
import 'widgets/feed_stories_strip.dart';
import '../../comments/presentation/show_post_comments_sheet.dart';
import '../../../app/app_router.dart';
import '../../../widgets/post_card_skeleton.dart';
import '../../../widgets/app_empty_state.dart';
import '../../../core/layout/floating_bottom_padding.dart';
import '../../ads/ads_order.dart';
import '../../ads/presentation/widgets/feed_ad_card.dart';
import '../../content/create_content_actions.dart';
import '../../navigation/application/feed_scroll_chrome.dart';

class NewFeedScreen extends ConsumerStatefulWidget {
  const NewFeedScreen({
    super.key,
    this.hideScaffold = false,

    /// Тип ленты с родителя ([MainFeedScreen]); если null — экран сам хранит фильтр (полный Scaffold).
    this.externalFeedType,
    this.externalSortMode,
    this.deferLoad = false,
  });

  /// Если true, не показывать Scaffold и AppBar (для использования внутри табов)
  final bool hideScaffold;

  /// См. [externalFeedType].
  final String? externalFeedType;

  /// Сортировка с родителя; если null — personalized.
  final FeedSortMode? externalSortMode;

  /// Не загружать ленту до первого показа таба (web).
  final bool deferLoad;

  @override
  ConsumerState<NewFeedScreen> createState() => _NewFeedScreenState();
}

class _NewFeedScreenState extends ConsumerState<NewFeedScreen>
    with AutomaticKeepAliveClientMixin {
  final ScrollController _scrollController = ScrollController();
  List<PostModel> _posts = [];
  List<FeedAdPlacement> _ads = [];
  List<FeedWatchNextItem> _watchNext = [];
  bool _isLoading = false;
  bool _hasMore = true;
  String? _nextCursor;
  String _feedType = 'all';
  FeedSortMode _sortMode = FeedSortMode.personalized;
  bool _pendingLoadMore = false;
  bool _loadKickoff = false;
  int _loadGeneration = 0;

  /// Последняя ошибка загрузки (таймаут / API недоступен) — не путать с «в БД нет постов».
  String? _lastLoadError;

  /// Посты с диска (офлайн / ошибка сети).
  bool _servingFromCache = false;
  Object? _cacheLoadError;
  StreamSubscription<UserRealtimeEvent>? _realtimeSub;
  VoidCallback? _apiReconnectedListener;
  VoidCallback? _apiReachabilityUiListener;

  /// Show cache strip only after a confirmed load error — not during hydrate.
  bool get _showCacheBanner =>
      _servingFromCache && _cacheLoadError != null;

  int _storiesRefreshToken = 0;

  Future<void> _refreshAll() async {
    setState(() => _storiesRefreshToken++);
    await _loadFeed(refresh: true);
  }

  void _onPostUpdated(PostModel updated) {
    final i = _posts.indexWhere((p) => p.id == updated.id);
    if (i == -1 || !mounted) return;
    final cur = _posts[i];
    if (cur.isLiked == updated.isLiked &&
        cur.likesCount == updated.likesCount &&
        cur.isSaved == updated.isSaved &&
        cur.isReposted == updated.isReposted &&
        cur.repostsCount == updated.repostsCount) {
      return;
    }
    setState(() => _posts[i] = updated);
  }

  String _cacheVariant([String? feedType, FeedSortMode? sortMode]) =>
      FeedCacheKeys.recommendations(
        feedType: feedType ?? _feedType,
        sort: (sortMode ?? _sortMode).value,
      );

  @override
  bool get wantKeepAlive => true;

  @override
  void initState() {
    super.initState();
    _feedType = widget.externalFeedType ?? 'all';
    _sortMode = widget.externalSortMode ?? FeedSortMode.personalized;
    _scrollController.addListener(_onScroll);
    final cached = FeedApiCache.peek(_cacheVariant());
    if (cached.isNotEmpty) {
      _posts = cached;
      _servingFromCache = true;
      _loadKickoff = true;
    }
    _realtimeSub = UserRealtimeService.instance.events.listen((event) {
      if (!mounted || event.event != 'sync') return;
      if (_isLoading) return;
      unawaited(_loadFeed(refresh: true));
    });
    _apiReconnectedListener = () {
      if (!mounted || _isLoading) return;
      unawaited(_loadFeed(refresh: true));
    };
    ApiReachabilityService.addReconnectedListener(_apiReconnectedListener!);
    _apiReachabilityUiListener = () {
      if (mounted) setState(() {});
    };
    ApiReachabilityService.instance.isApiReachable
        .addListener(_apiReachabilityUiListener!);
    if (!widget.deferLoad) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        setState(() => _loadKickoff = true);
        _loadFeed(refresh: true);
      });
    }
  }

  @override
  void didUpdateWidget(NewFeedScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.deferLoad != oldWidget.deferLoad &&
        !widget.deferLoad &&
        !_loadKickoff) {
      setState(() => _loadKickoff = true);
      _loadFeed(refresh: true);
    }
    final ext = widget.externalFeedType;
    if (ext != null && ext != oldWidget.externalFeedType) {
      _feedType = ext;
      _loadFeed(refresh: true);
    }
    final sort = widget.externalSortMode;
    if (sort != null && sort != oldWidget.externalSortMode) {
      _sortMode = sort;
      _loadFeed(refresh: true);
    }
  }

  @override
  void dispose() {
    _realtimeSub?.cancel();
    if (_apiReconnectedListener != null) {
      ApiReachabilityService.removeReconnectedListener(_apiReconnectedListener!);
    }
    if (_apiReachabilityUiListener != null) {
      ApiReachabilityService.instance.isApiReachable
          .removeListener(_apiReachabilityUiListener!);
    }
    _scrollController.dispose();
    super.dispose();
  }

  void _onScroll() {
    FeedPaginationHelper.onScroll(
      controller: _scrollController,
      isLoading: _isLoading,
      hasMore: _hasMore,
      loadMore: _loadMore,
    );
  }

  Future<void> _loadFeed({bool refresh = false}) async {
    if (_isLoading && !refresh) {
      if (!refresh) _pendingLoadMore = true;
      return;
    }

    final requestId = ++_loadGeneration;
    final requestedFeedType = _feedType;
    final requestedSortMode = _sortMode;
    final requestedCacheVariant =
        _cacheVariant(requestedFeedType, requestedSortMode);

    if (refresh) {
      final cached = await FeedApiCache.load(requestedCacheVariant);
      if (!mounted) return;
      if (requestId != _loadGeneration) return;
      if (cached.isNotEmpty) {
        setState(() {
          _posts = mergeIncomingFeedPosts(_posts, cached);
          _nextCursor = null;
          _hasMore = true;
          _isLoading = true;
          _lastLoadError = null;
          _servingFromCache = true;
          _cacheLoadError = null;
        });
      } else {
        setState(() {
          _isLoading = true;
          _posts = [];
          _nextCursor = null;
          _hasMore = true;
          _lastLoadError = null;
          _servingFromCache = false;
          _cacheLoadError = null;
        });
      }
    } else {
      setState(() => _isLoading = true);
    }

    if (refresh && !feedDeviceOnline()) {
      if (_posts.isNotEmpty) {
        if (mounted && requestId == _loadGeneration) {
          setState(() {
            _isLoading = false;
            _cacheLoadError = 'offline';
          });
        }
        return;
      }
      final cached = await FeedApiCache.load(requestedCacheVariant);
      if (!mounted) return;
      if (requestId != _loadGeneration) return;
      if (cached.isNotEmpty) {
        setState(() {
          _posts = mergeIncomingFeedPosts(_posts, cached);
          _nextCursor = null;
          _hasMore = false;
          _lastLoadError = null;
          _servingFromCache = true;
          _cacheLoadError = 'offline';
          _isLoading = false;
        });
        return;
      }
    }

    try {
      final response = await FeedService.getFeed(
        cursor: refresh ? null : _nextCursor,
        limit: 20,
        feedType: requestedFeedType,
        sortMode: requestedSortMode,
      );

      if (!mounted) return;
      if (requestId != _loadGeneration) return;
      final nextPosts = refresh
          ? mergeIncomingFeedPosts(_posts, response.items)
          : <PostModel>[..._posts, ...response.items];
      setState(() {
        _posts = nextPosts;
        _ads = refresh ? response.ads : _ads;
        _watchNext = refresh ? response.watchNext : _watchNext;
        _nextCursor = response.nextCursor;
        _hasMore = response.hasMore;
        _lastLoadError = null;
        _servingFromCache = false;
        _cacheLoadError = null;
      });
      await FeedApiCache.save(requestedCacheVariant, nextPosts);
    } catch (e) {
      if (mounted) {
        if (requestId != _loadGeneration) return;
        if (FeedLoadHelper.isSessionError(e)) {
          await FeedLoadHelper.clearSessionIfExpired(e);
          if (!mounted || requestId != _loadGeneration) return;
        }
        final cached = await FeedApiCache.load(requestedCacheVariant);
        if (!mounted) return;
        if (requestId != _loadGeneration) return;
        if (cached.isNotEmpty) {
          setState(() {
            _posts = mergeIncomingFeedPosts(_posts, cached);
            _nextCursor = null;
            _hasMore = false;
            _lastLoadError = null;
            _servingFromCache = true;
            _cacheLoadError = e;
          });
        } else {
          final short = FeedLoadHelper.feedLoadErrorMessage(e);
          setState(() {
            _lastLoadError = short;
          });
        }
      }
    } finally {
      final stillMounted = mounted;
      if (stillMounted && requestId == _loadGeneration) {
        setState(() => _isLoading = false);
      }
      final runPending = _pendingLoadMore;
      _pendingLoadMore = false;
      if (runPending &&
          _hasMore &&
          stillMounted &&
          requestId == _loadGeneration) {
        await _loadFeed(refresh: false);
      }
      if (stillMounted &&
          requestId == _loadGeneration &&
          _hasMore &&
          !_isLoading) {
        FeedPaginationHelper.scheduleFillViewport(
          controller: _scrollController,
          isLoading: _isLoading,
          hasMore: _hasMore,
          loadMore: _loadMore,
        );
      }
    }
  }

  Future<void> _loadMore() async {
    await _loadFeed(refresh: false);
  }

  Widget _buildWatchNext() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Смотреть дальше',
            style: Theme.of(context).textTheme.titleSmall?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 36,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: _watchNext.length,
              separatorBuilder: (_, __) => const SizedBox(width: 8),
              itemBuilder: (context, index) {
                final item = _watchNext[index];
                final label = (item.title ?? item.description ?? 'Пост').trim();
                return ActionChip(
                  label: Text(
                    label.isEmpty ? 'Пост ${item.id}' : label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  onPressed: () => context.push(PostFeedRoute.pathFor(item.id)),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  double _listBottomPadding(BuildContext context, bool chromeHidden) {
    final safeBottom = MediaQuery.paddingOf(context).bottom;
    if (chromeHidden) return safeBottom + 12;
    return floatingBottomPadding(context);
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);

    final showInitialPlaceholder =
        !_loadKickoff && _posts.isEmpty && !_isLoading;
    final emptyOrLoading = showInitialPlaceholder ||
            (_posts.isEmpty && _isLoading)
        ? ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.only(bottom: 24),
            children: [
              FeedStoriesStrip(refreshToken: _storiesRefreshToken),
              const PostCardSkeleton(),
              const PostCardSkeleton(),
              const PostCardSkeleton(),
            ],
          )
        : _posts.isEmpty
            ? ValueListenableBuilder<bool>(
                valueListenable: feedScrollChromeHidden,
                builder: (context, chromeHidden, _) {
                  return CustomScrollView(
                    physics: const AlwaysScrollableScrollPhysics(),
                    slivers: [
                      SliverToBoxAdapter(
                        child: FeedStoriesStrip(
                          refreshToken: _storiesRefreshToken,
                        ),
                      ),
                      SliverPadding(
                        padding: EdgeInsets.only(
                          bottom: _listBottomPadding(context, chromeHidden),
                        ),
                        sliver: SliverFillRemaining(
                          hasScrollBody: false,
                          child: AppEmptyState(
                            icon: Icons.dynamic_feed_outlined,
                            title: _lastLoadError != null
                                ? 'Не удалось загрузить ленту'
                                : 'Пока нет постов',
                            subtitle: _lastLoadError ??
                                'Обновите ленту или смените фильтр в меню выше.',
                            action: FeedLoadHelper.asksToSignIn(_lastLoadError)
                                ? FilledButton.icon(
                                    onPressed: () =>
                                        context.go(LoginRoute.path),
                                    icon: const Icon(Icons.login),
                                    label: const Text('Войти'),
                                  )
                                : FilledButton.icon(
                                    onPressed: () => unawaited(_refreshAll()),
                                    icon: const Icon(Icons.refresh),
                                    label: Text(
                                      _lastLoadError != null
                                          ? 'Повторить'
                                          : 'Обновить',
                                    ),
                                  ),
                          ),
                        ),
                      ),
                    ],
                  );
                },
              )
            : ValueListenableBuilder<bool>(
                valueListenable: feedScrollChromeHidden,
                builder: (context, chromeHidden, _) {
                  return ListView.builder(
                    controller: _scrollController,
                    physics: const AlwaysScrollableScrollPhysics(),
                    cacheExtent: kIsWeb ? 200 : 250,
                    addAutomaticKeepAlives: false,
                    addRepaintBoundaries: true,
                    padding: EdgeInsets.only(
                        bottom: _listBottomPadding(context, chromeHidden)),
                    itemCount: 1 +
                        (_showCacheBanner ? 1 : 0) +
                        mergeFeedRows(posts: _posts, ads: _ads).length +
                        (_hasMore ? 1 : 0),
                    itemBuilder: (context, index) {
                      if (index == 0) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            FeedStoriesStrip(
                              refreshToken: _storiesRefreshToken,
                            ),
                            if (_watchNext.isNotEmpty) _buildWatchNext(),
                          ],
                        );
                      }
                      final banner = _showCacheBanner ? 1 : 0;
                      final adj = index - 1;
                      if (banner == 1 && adj == 0) {
                        final scheme = Theme.of(context).colorScheme;
                        return Padding(
                          padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                          child: Material(
                            color: scheme.secondaryContainer
                                .withValues(alpha: 0.95),
                            borderRadius: BorderRadius.circular(12),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 8,
                              ),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.offline_pin_outlined,
                                    size: 20,
                                    color: scheme.onSecondaryContainer,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      FeedLoadHelper.cacheBannerMessage(
                                        _cacheLoadError ?? '',
                                      ),
                                      style: Theme.of(context)
                                          .textTheme
                                          .bodySmall
                                          ?.copyWith(
                                            color: scheme.onSecondaryContainer,
                                          ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        );
                      }
                      final rows = mergeFeedRows(posts: _posts, ads: _ads);
                      final rowIndex = adj - banner;
                      if (rowIndex >= 0 && rowIndex < rows.length) {
                        final row = rows[rowIndex];
                        final ad = row.ad;
                        if (ad != null) {
                          return FeedAdCard(
                            key: ValueKey('recommendations_ad_${ad.campaignId}'),
                            item: ad,
                            onHidden: () {
                              setState(() {
                                _ads = _ads
                                    .where((e) => e.item.campaignId != ad.campaignId)
                                    .toList();
                              });
                            },
                          );
                        }
                        final post = row.post as PostModel;
                        final postIndex = row.postPosition ?? 0;
                        return FeedExposureTracker(
                          post: post,
                          feedSurface: 'recommendations_$_feedType',
                          position: postIndex,
                          child: NewPostCard(
                            key: ValueKey('recommendations_post_${post.id}'),
                            post: post,
                            onPostUpdated: _onPostUpdated,
                            onCommentTap: () {
                              FeedAnalyticsService.openDetail(
                                post,
                                source: 'recommendations_$_feedType',
                                target: 'comments',
                              );
                              return showPostCommentsSheet(
                                context,
                                postId: post.id,
                                post: post,
                                onCommentsCountChanged: (n) {
                                  final i = _posts
                                      .indexWhere((p) => p.id == post.id);
                                  if (i == -1 || !mounted) return;
                                  if (_posts[i].commentsCount == n) return;
                                  setState(() {
                                    _posts[i] =
                                        _posts[i].copyWith(commentsCount: n);
                                  });
                                },
                              );
                            },
                            onPostDeleted: () {
                              setState(() {
                                _posts.removeWhere((p) => p.id == post.id);
                              });
                            },
                            onAuthorTap: () {
                              if (post.repostedBy != null) {
                                context.push(ProfileRoute.withUserId(
                                    post.repostedBy!.id));
                              } else if (post.communityId != null) {
                                context.push(ChannelDetailRoute.pathFor(
                                    post.communityId!));
                              } else {
                                context
                                    .push(ProfileRoute.withUserId(post.userId));
                              }
                            },
                          ),
                        );
                      }
                      if (_hasMore &&
                          adj ==
                              banner +
                                  mergeFeedRows(posts: _posts, ads: _ads)
                                      .length) {
                        if (!_isLoading) {
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (mounted && !_isLoading && _hasMore) {
                              _loadMore();
                            }
                          });
                        }
                        return Center(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: CircularProgressIndicator(
                              color: Theme.of(context).colorScheme.primary,
                            ),
                          ),
                        );
                      }
                      return const SizedBox.shrink();
                    },
                  );
                },
              );

    final bodyContent = FeedScrollChromeListener(
      enabled: widget.hideScaffold,
      child: RefreshIndicator(
        onRefresh: _refreshAll,
        child: emptyOrLoading,
      ),
    );

    if (widget.hideScaffold) {
      return bodyContent;
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('Лента'),
        actions: [
          IconButton(
            icon: const Icon(Icons.video_library),
            onPressed: () => context.go(ReelsRoute.path),
            tooltip: 'Рилсы',
          ),
          IconButton(
            icon: const Icon(Icons.search),
            onPressed: () => context.push(SearchRoute.path),
            tooltip: 'Поиск',
          ),
          PopupMenuButton<String>(
            tooltip: 'Фильтр',
            onSelected: (value) {
              setState(() {
                _feedType = value;
              });
              _loadFeed(refresh: true);
            },
            itemBuilder: (context) => [
              PopupMenuItem(
                value: 'all',
                child: Text(
                  'Все',
                  style: TextStyle(
                      fontWeight: _feedType == 'all' ? FontWeight.bold : null),
                ),
              ),
              PopupMenuItem(
                value: 'photos',
                child: Text(
                  'Фото',
                  style: TextStyle(
                      fontWeight:
                          _feedType == 'photos' ? FontWeight.bold : null),
                ),
              ),
              PopupMenuItem(
                value: 'reels',
                child: Text(
                  'Рилсы',
                  style: TextStyle(
                      fontWeight:
                          _feedType == 'reels' ? FontWeight.bold : null),
                ),
              ),
            ],
            child: const Padding(
              padding: EdgeInsets.all(16),
              child: Icon(Icons.filter_list),
            ),
          ),
        ],
      ),
      body: bodyContent,
      floatingActionButton: FloatingActionButton(
        tooltip: 'Создать',
        onPressed: () =>
            showCreateContentSheet(context, ref: ref, includeReel: true),
        child: const Icon(Icons.add),
      ),
    );
  }
}
