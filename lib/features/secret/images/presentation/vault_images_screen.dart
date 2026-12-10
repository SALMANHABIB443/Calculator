import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../../../core/design/app_palette.dart';
import '../../../../core/design/app_spacing.dart';
import '../../../../core/design/app_typography.dart';
import '../../../../core/widgets/core_widgets.dart';
import '../../data/device_storage_repository.dart';
import '../domain/vault_image.dart';
import 'vault_gallery_widgets.dart';
import 'vault_image_viewer.dart';
import 'vault_images_controller.dart';
import 'vault_images_providers.dart';
import 'vault_images_state.dart';
import '../../presentation/vault_search_header.dart';

/// Private image gallery: Pictures / Albums / Favorites / Trash (D-116).
///
/// Reuses the app's own chrome (`SecondaryPageScaffold`, selection header,
/// confirmation dialog, empty state) so it reads as part of this app rather
/// than a copied gallery. The 3-column grid, circular selection checks, and
/// bottom Create/Share/Delete/More bar follow the screenshot behaviour.
class VaultImagesScreen extends ConsumerStatefulWidget {
  const VaultImagesScreen({super.key, this.albumId, this.albumTitle});

  /// When non-null, this screen is an **album-details page** scoped to
  /// [albumId] rather than the tabbed gallery: the top tab row and the bottom
  /// nav are hidden and the header carries [albumTitle]. The `all`,
  /// `favorites`, and `recent` virtual ids are accepted the same way, so the
  /// Quick Access rows open a page too.
  ///
  /// The page is pushed on its own `MaterialPageRoute` (see
  /// [_VaultImagesScreenState._openAlbum]) rather than shown by flipping
  /// `_albumId` in place, which is what used to leave Back exiting the whole
  /// Gallery instead of returning to the Albums list.
  final String? albumId;

  /// The label the album-details header shows. Ignored in gallery mode.
  final String? albumTitle;

  static const Key searchFieldKey = Key('vault-images-search');
  static const Key addButtonKey = Key('vault-images-add');
  static const Key gridKey = Key('vault-images-grid');

  @override
  ConsumerState<VaultImagesScreen> createState() => _VaultImagesScreenState();
}

enum _VaultTab { pictures, albums, favorites, trash }

class _VaultImagesScreenState extends ConsumerState<VaultImagesScreen>
    with WidgetsBindingObserver {
  _VaultTab _tab = _VaultTab.pictures;
  String _albumId = 'all';
  String _query = '';
  bool _searching = false;
  final Set<String> _selected = <String>{};
  bool _importing = false;
  String? _importLabel;
  bool _creatingAlbum = false;
  final TextEditingController _searchController = TextEditingController();

  /// Drives the grid's scroll position, including the auto-scroll a drag uses
  /// to reach photos that started off screen (D-120).
  final ScrollController _scrollController = ScrollController();

  /// One future per preview, kept across rebuilds. `FutureBuilder` used to be
  /// handed a new `readBytes()` future on every selection tap, chrome rebuild,
  /// or scroll event, so the same photo was re-read from disk over and over.
  final Map<String, Future<Uint8List?>> _thumbnailFutures =
      <String, Future<Uint8List?>>{};

  /// Keys already scheduled for preloading, so a scroll never queues the same
  /// four reads twice.
  final Set<String> _warmedThumbnails = <String>{};
  static const int _prefetchAhead = 4;

  /// Completed futures keep their preview bytes alive. Drop the ones far
  /// outside the visible window so a long scroll through a big vault cannot
  /// grow this map without bound.
  static const int _thumbnailCacheLimit = 96;

  bool get _selecting => _selected.isNotEmpty;

  /// True when this instance is a pushed album-details page (see
  /// [VaultImagesScreen.albumId]).
  bool get _albumDetail => widget.albumId != null;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final albumId = widget.albumId;
    if (albumId != null) {
      _tab = _VaultTab.albums;
      _albumId = albumId;
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _searchController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Hide sensitive UI the moment the app backgrounds (vault security).
    if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.inactive) {
      if (_selected.isNotEmpty && mounted) setState(_selected.clear);
    }
  }

  List<VaultImage> _currentList(VaultImagesState gallery) {
    switch (_tab) {
      case _VaultTab.pictures:
        return gallery.search(_query);
      case _VaultTab.albums:
        if (_query.trim().isNotEmpty) {
          final inAlbum = gallery.inAlbum(_albumId).map((e) => e.id).toSet();
          return gallery
              .search(_query)
              .where((e) => inAlbum.contains(e.id))
              .toList();
        }
        return gallery.inAlbum(_albumId);
      case _VaultTab.favorites:
        if (_query.trim().isNotEmpty) {
          final favs = gallery.favorites.map((e) => e.id).toSet();
          return gallery
              .search(_query)
              .where((e) => favs.contains(e.id))
              .toList();
        }
        return gallery.sorted(gallery.favorites);
      case _VaultTab.trash:
        return gallery.sorted(gallery.trash);
    }
  }

  void _toggleSelect(VaultImage image) {
    setState(() {
      if (_selected.contains(image.id)) {
        _selected.remove(image.id);
      } else {
        _selected.add(image.id);
      }
    });
  }

  void _selectAll(List<VaultImage> list) {
    setState(() {
      if (list.every(_selected.contains)) {
        _selected.clear();
      } else {
        _selected.addAll(list.map((e) => e.id));
      }
    });
  }

  /// Starts a long-press-and-drag selection (D-120).
  ///
  /// The photo under the press is entered, and the drag's direction comes back
  /// as the return value: an unselected photo means the drag adds, an already
  /// chosen one means it removes.
  bool _beginDrag(String id) {
    final selecting = !_selected.contains(id);
    setState(() {
      if (selecting) {
        _selected.add(id);
      } else {
        _selected.remove(id);
      }
    });
    return selecting;
  }

  /// Applies the drag's mode to one photo it passed over (D-120).
  ///
  /// *Sets* rather than toggles, so a finger that drifts back over a photo does
  /// not undo what it just did.
  void _paintDrag(String id, bool select) {
    if (select == _selected.contains(id)) return;
    setState(() {
      if (select) {
        _selected.add(id);
      } else {
        _selected.remove(id);
      }
    });
  }

  /// True when [id] is a real album in the current gallery state — not one of
  /// the virtual rows (`all`, `favorites`, `recent`) the Albums landing page
  /// also lists. Virtual rows must never become a picture's `albumIds` entry.
  bool _isConcreteAlbumId(WidgetRef ref, String id) {
    final albums = ref.read(vaultImagesProvider).valueOrNull?.albums;
    if (albums == null) return false;
    return albums.any((album) => album.id == id);
  }

  @override
  Widget build(BuildContext context) {
    final gallery = ref.watch(vaultImagesProvider);
    return gallery.when(
      loading: () => SecondaryPageScaffold(
        header: const SecondaryPageHeader(),
        body: const Center(child: CircularProgressIndicator()),
      ),
      error: (error, _) => SecondaryPageScaffold(
        header: const SecondaryPageHeader(),
        body: EmptyState(
          icon: Icons.broken_image_outlined,
          title: 'Could not open the gallery',
          message: 'Your photos are still safe. Try again.',
          action: FilledButton(
            onPressed: () => ref.invalidate(vaultImagesProvider),
            child: const Text('Try again'),
          ),
        ),
      ),
      data: (state) => _buildLoaded(context, state),
    );
  }

  Widget _buildLoaded(BuildContext context, VaultImagesState gallery) {
    final list = _currentList(gallery);
    final allSelected =
        list.isNotEmpty && list.every((e) => _selected.contains(e.id));
    return SecondaryPageScaffold(
      header: _header(gallery, list, allSelected),
      body: Column(
        children: [
          if (!_selecting && !_albumDetail && !_searching) _tabRow(),
          // Selection mode, the album-details page, and search all hide the tab
          // row, so each needs its own gap under the header. The album page
          // used to fall through with none, leaving the grid glued to the
          // header icons.
          if (_selecting || _albumDetail || _searching)
            const SizedBox(height: AppSpacing.lg),
          Expanded(child: _content(context, gallery, list)),
          if (!_selecting && !_albumDetail && !_searching) _bottomTabs(),
          if (_selecting) _selectionBar(gallery, list),
          if (_importing) _importBanner(),
        ],
      ),
    );
  }

  /// The top row: the gallery's own header, or the shared search bar when a
  /// search is open (and no selection has taken the row over).
  Widget _header(
    VaultImagesState gallery,
    List<VaultImage> list,
    bool allSelected,
  ) {
    if (!_selecting && _searching) {
      return VaultSearchHeader(
        fieldKey: VaultImagesScreen.searchFieldKey,
        controller: _searchController,
        query: _query,
        hintText: 'Search name, album, or date',
        onChanged: (value) => setState(() => _query = value),
        onClose: _closeSearch,
      );
    }
    return VaultGalleryHeader(
      selecting: _selecting,
      selectedCount: _selected.length,
      allSelected: allSelected,
      onCancel: () => setState(_selected.clear),
      onSelectAll: () => _selectAll(list),
      onSearch: () => setState(() => _searching = true),
      onMore: () => _showMoreSheet(gallery),
    );
  }

  void _closeSearch() {
    setState(() {
      _searching = false;
      _query = '';
      _searchController.clear();
    });
  }

  /// Begins a selection, leaving search first: the selection header and the
  /// search bar cannot both own the top row, and a long-press from search means
  /// the user has chosen the grid over the query.
  void _startSelection(String id) {
    setState(() {
      if (_searching) {
        _searching = false;
        _query = '';
        _searchController.clear();
      }
      _selected.add(id);
    });
  }

  /// Top text tabs. No numeric counters — the active tab is marked by a
  /// small white underline pill instead of a filled background, which keeps
  /// the row calm while still making the current tab unmistakable.
  Widget _tabRow() {
    Widget tab(_VaultTab tab, String label) {
      final active = _tab == tab;
      return Expanded(
        child: InkWell(
          onTap: () => setState(() {
            _tab = tab;
            _selected.clear();
          }),
          borderRadius: BorderRadius.circular(AppRadius.card),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: context.type.rowTitle.copyWith(
                    color: active
                        ? context.appColors.textPrimary
                        : context.appColors.textSecondary,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
                const SizedBox(height: 6),
                // Reserved transparent slot for inactive tabs so selecting
                // one never shifts the row.
                Container(
                  width: 24,
                  height: 2.5,
                  decoration: BoxDecoration(
                    color: active
                        ? context.appColors.textPrimary
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.screenHorizontal,
        vertical: AppSpacing.sm,
      ),
      child: Row(
        children: [
          tab(_VaultTab.pictures, 'Pictures'),
          tab(_VaultTab.albums, 'Albums'),
          tab(_VaultTab.favorites, 'Favorites'),
          tab(_VaultTab.trash, 'Trash'),
        ],
      ),
    );
  }

  Widget _content(
    BuildContext context,
    VaultImagesState gallery,
    List<VaultImage> list,
  ) {
    if (!_albumDetail &&
        _tab == _VaultTab.albums &&
        _albumId == 'all' &&
        _query.isEmpty) {
      return _albumsList(gallery);
    }
    if (list.isEmpty) return _emptyContent(context);
    return _photoGrid(context, list);
  }

  Widget _emptyContent(BuildContext context) {
    if (_query.trim().isNotEmpty) {
      return const EmptyState(
        icon: Icons.search_off,
        title: 'No photos found',
        message: 'Try a different name, album, or date.',
      );
    }
    if (_tab == _VaultTab.trash) {
      // The design's own trash rather than Material's `delete_outline`, so the
      // Trash tab wears the same delete glyph as the rest of the app (D-119).
      return EmptyState(
        iconWidget: AppTrashIcon(color: context.appColors.textSecondary),
        title: 'Trash is empty',
        message: 'Deleted photos rest here for 30 days.',
      );
    }
    if (_tab == _VaultTab.favorites) {
      return const EmptyState(
        icon: Icons.favorite_border,
        title: 'No favorites yet',
        message: 'Tap the heart on any photo to keep it here.',
      );
    }
    return EmptyState(
      icon: Icons.image_outlined,
      title: 'No private photos yet',
      message: 'Import photos to keep them private to this vault.',
      iconSize: AppIconSize.illustration,
      action: FilledButton.icon(
        key: VaultImagesScreen.addButtonKey,
        onPressed: _pickAndImport,
        icon: const Icon(Icons.add),
        label: const Text('Add Photos'),
      ),
    );
  }

  Widget _photoGrid(BuildContext context, List<VaultImage> list) {
    // Warm the first four previews before the first frame is painted, and
    // re-warm as the list scrolls. `_warmThumbnails` is idempotent, so calling
    // it from a rebuild costs nothing once the keys are in the cache.
    _warmThumbnails(list, 0);
    _trimThumbnailCaches(list, 0);
    return Stack(
      children: [
        // D-120: hold the grid and drag to paint a selection across the tiles.
        // Plain swipes still scroll, because the region only claims a press that
        // does not move first.
        DragSelectRegion(
          controller: _scrollController,
          onBegin: _beginDrag,
          onPaint: _paintDrag,
          child: NotificationListener<ScrollNotification>(
            onNotification: (notification) {
              if (notification is ScrollUpdateNotification ||
                  notification is ScrollEndNotification) {
                final first = _firstVisibleIndex(context, list);
                _warmThumbnails(list, first);
                _trimThumbnailCaches(list, first);
              }
              return false;
            },
            child: GridView.builder(
              key: VaultImagesScreen.gridKey,
              controller: _scrollController,
              padding: const EdgeInsets.all(2),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                crossAxisSpacing: 2,
                mainAxisSpacing: 2,
              ),
              itemCount: list.length,
              itemBuilder: (context, index) {
                final image = list[index];
                final selected = _selected.contains(image.id);
                return DragSelectItem(
                  id: image.id,
                  child: FutureBuilder<Uint8List?>(
                    future: _thumbnail(image),
                    builder: (context, snapshot) {
                      return VaultGridTile(
                        image: image,
                        bytes: snapshot.data,
                        loading:
                            snapshot.connectionState != ConnectionState.done,
                        selected: selected,
                        selecting: _selecting,
                        onTap: () {
                          if (_selecting) {
                            _toggleSelect(image);
                          } else {
                            _openViewer(list, index);
                          }
                        },
                      );
                    },
                  ),
                );
              },
            ),
          ),
        ),
        if (_tab == _VaultTab.pictures || _albumDetail)
          Positioned(
            right: 16,
            bottom: 16,
            // Always in the tree while the Pictures tab is showing, so entering
            // and leaving selection mode animates instead of popping. On select
            // it scales down and fades out; on deselect it grows back in.
            child: AnimatedScale(
              scale: _selecting ? 0.0 : 1.0,
              duration: const Duration(milliseconds: 200),
              curve: Curves.easeInOut,
              child: AnimatedOpacity(
                opacity: _selecting ? 0.0 : 1.0,
                duration: const Duration(milliseconds: 200),
                curve: Curves.easeInOut,
                child: IgnorePointer(
                  ignoring: _selecting,
                  child: FloatingActionButton(
                    key: VaultImagesScreen.addButtonKey,
                    heroTag: 'vault-add',
                    tooltip: 'Add Photos',
                    onPressed: _pickAndImport,
                    // Inverted contrast: a white disc with a dark plus in the
                    // dark theme, and a black disc with a white plus in the
                    // white theme — the same pairing the snackbar uses.
                    backgroundColor: context.appColors.textPrimary,
                    foregroundColor: context.appColors.background,
                    shape: const CircleBorder(),
                    child: const Icon(Icons.add),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  /// One cell of the bottom bar, shared by the navigation tabs and the
  /// selection actions.
  ///
  /// Both bars must be the same height — the selection bar replaces the tabs in
  /// place — so the icon, label, and active-pill slot live in exactly one
  /// builder rather than in two copies that can drift apart. [icon] is a widget
  /// so a caller can hand in a colour-schemed [Icon] or the painted
  /// [AppTrashIcon] (D-119); the pill is always present, transparent when
  /// [active] is false, so every item reserves the same vertical space.
  Widget _bottomBarItem({
    required Widget icon,
    required String label,
    required Color labelColor,
    bool active = false,
    required VoidCallback onTap,
  }) {
    return Expanded(
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.only(
            top: AppSpacing.md,
            bottom: AppSpacing.sm,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              icon,
              const SizedBox(height: 4),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: context.type.caption.copyWith(
                  color: labelColor,
                  fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                ),
              ),
              const SizedBox(height: 4),
              Container(
                width: 16,
                height: 2.5,
                decoration: BoxDecoration(
                  color: active ? labelColor : Colors.transparent,
                  borderRadius: BorderRadius.circular(2),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Bottom navigation. Minimal: 22 px glyphs, caption labels, and a small
  /// white bar under the active item instead of a filled background. The bar
  /// slot is reserved for every item so switching never shifts the row, and
  /// [SafeArea] keeps it clear of gesture insets on any screen size.
  Widget _bottomTabs() {
    // [buildIcon] takes the active/inactive colour so the bar can carry the
    // painted [AppTrashIcon] (the History screen's delete glyph, D-119) as well
    // as Material [Icon]s — a painted glyph does not read `IconTheme`.
    Widget item(
      _VaultTab tab,
      Widget Function(Color color) buildIcon,
      String label,
    ) {
      final active = _tab == tab;
      final color = active
          ? context.appColors.textPrimary
          : context.appColors.textSecondary;
      return _bottomBarItem(
        icon: buildIcon(color),
        label: label,
        labelColor: color,
        active: active,
        onTap: () => setState(() {
          _tab = tab;
          _selected.clear();
        }),
      );
    }

    return SafeArea(
      top: false,
      child: Container(
        key: const Key('vault-bottom-tabs'),
        decoration: BoxDecoration(
          color: context.appColors.surface,
          border: Border(top: BorderSide(color: context.appColors.divider)),
        ),
        child: Row(
          children: [
            item(
              _VaultTab.pictures,
              (color) => Icon(Icons.image_outlined, color: color, size: 22),
              'Pictures',
            ),
            item(
              _VaultTab.albums,
              (color) =>
                  Icon(Icons.photo_album_outlined, color: color, size: 22),
              'Albums',
            ),
            item(
              _VaultTab.favorites,
              (color) => Icon(Icons.favorite_border, color: color, size: 22),
              'Favorites',
            ),
            item(
              _VaultTab.trash,
              (color) => AppTrashIcon(color: color),
              'Trash',
            ),
          ],
        ),
      ),
    );
  }

  // [icon] is a widget so the bar can carry the painted [AppTrashIcon] (the
  // History screen's delete glyph) as well as Material [Icon]s.
  Widget _selectionBar(VaultImagesState gallery, List<VaultImage> list) {
    Widget action(Widget icon, String label, VoidCallback onTap) {
      return _bottomBarItem(
        icon: IconTheme(
          data: IconThemeData(
            color: context.appColors.textPrimary,
            size: AppSizes.rowIcon,
          ),
          child: icon,
        ),
        label: label,
        labelColor: context.appColors.textPrimary,
        onTap: onTap,
      );
    }

    return SafeArea(
      top: false,
      child: Container(
        key: const Key('vault-selection-bar'),
        decoration: BoxDecoration(
          color: context.appColors.surface,
          border: Border(top: BorderSide(color: context.appColors.divider)),
        ),
        child: Row(
          children: [
            if (_tab == _VaultTab.trash) ...[
              action(const Icon(Icons.restore), 'Restore', _restoreSelected),
              action(
                const Icon(Icons.share_outlined),
                'Share',
                () => _shareSelected(list),
              ),
              action(const AppTrashIcon(), 'Delete', _deletePermanentlyDialog),
            ] else ...[
              action(
                const Icon(Icons.create_new_folder_outlined),
                'Create',
                () {
                  _addToAlbumSheet(gallery);
                },
              ),
              action(
                const Icon(Icons.share_outlined),
                'Share',
                () => _shareSelected(list),
              ),
              action(const AppTrashIcon(), 'Delete', _deleteDialog),
            ],
            action(
              const Icon(Icons.more_vert),
              'More',
              () => _showMoreSheet(gallery),
            ),
          ],
        ),
      ),
    );
  }

  /// Cache key for a preview. Previews are kept in one private folder and are
  /// shared by the Pictures and Trash grids, so the trashed flag is not part of
  /// the key.
  String _thumbnailKey(VaultImage image) => image.vaultFileName;

  /// The grid's future, minted once per photo. A rebuild reuses the in-flight
  /// or completed read instead of starting over from the full-size original.
  Future<Uint8List?> _thumbnail(VaultImage image) {
    return _thumbnailFutures.putIfAbsent(
      _thumbnailKey(image),
      () => ref
          .read(vaultImageStoreProvider)
          .readThumbnail(image.vaultFileName, trashed: image.isTrashed),
    );
  }

  /// Schedules the next [_prefetchAhead] previews after [start].
  ///
  /// This is what makes a swipe feel instant: by the time tile N has painted,
  /// N+1..N+4 are already decoded in the store's thumbnail cache. Reads are
  /// deduplicated by key, so a drag that crosses many tiles cannot queue the
  /// same work repeatedly.
  void _warmThumbnails(List<VaultImage> list, int start) {
    final store = ref.read(vaultImageStoreProvider);
    for (var i = start; i < list.length && i < start + _prefetchAhead; i++) {
      final image = list[i];
      final key = _thumbnailKey(image);
      if (!_warmedThumbnails.add(key)) continue;
      _thumbnailFutures.putIfAbsent(
        key,
        () =>
            store.readThumbnail(image.vaultFileName, trashed: image.isTrashed),
      );
    }
  }

  /// Keeps only a bounded window around [start] in the future maps. Entries
  /// are cheap to recreate: the store still holds the small preview in its own
  /// bounded cache, so a rebuild only re-reads a few KB if anything.
  void _trimThumbnailCaches(List<VaultImage> list, int start) {
    if (_thumbnailFutures.length <= _thumbnailCacheLimit || list.isEmpty) {
      return;
    }
    final from = (start - 6).clamp(0, list.length - 1);
    final to = (start + 24).clamp(0, list.length - 1);
    final keep = <String>{
      for (var i = from; i <= to; i++) _thumbnailKey(list[i]),
    };
    for (final key in _thumbnailFutures.keys.toList()) {
      if (!keep.contains(key)) _thumbnailFutures.remove(key);
    }
    _warmedThumbnails.retainWhere(keep.contains);
  }

  /// Approximate first visible row from the scroll offset. The grid uses
  /// square 3-column tiles, so a row is one tile tall including its 2px gap.
  int _firstVisibleIndex(BuildContext context, List<VaultImage> list) {
    if (list.isEmpty || !_scrollController.hasClients) return 0;
    final width = MediaQuery.sizeOf(context).width;
    final tile = (width - 8) / 3; // 2px outer padding + two 2px gaps
    if (tile <= 0) return 0;
    return (_scrollController.offset / (tile + 2)).floor().clamp(
      0,
      list.length - 1,
    );
  }

  void _openViewer(List<VaultImage> list, int index) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => VaultImageViewer(images: list, initialIndex: index),
      ),
    );
  }

  Future<void> _pickAndImport() async {
    if (_importing) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final imagePicker = ref.read(vaultImagePickerProvider);
      final picked = await imagePicker.pickMultiImage();
      if (picked.isEmpty) return;
      if (!mounted) return;
      // Importing from inside a concrete album tags the new pictures with
      // that album in the same save (Bug 2). Virtual rows (`all`,
      // `favorites`, `recent`) and the other tabs import into Pictures only.
      final targetAlbumId =
          (_tab == _VaultTab.albums && _isConcreteAlbumId(ref, _albumId))
          ? _albumId
          : null;
      setState(() {
        _importing = true;
        _importLabel = 'Importing ${picked.length} photos…';
      });
      final result = await ref
          .read(vaultImagesProvider.notifier)
          .importPickedFiles(picked, albumId: targetAlbumId);
      if (!mounted) return;
      setState(() {
        _importing = false;
        _importLabel = null;
      });
      final parts = <String>[];
      if (result.imported > 0) parts.add('${result.imported} imported');
      if (result.failed > 0) parts.add('${result.failed} failed');
      messenger.showSnackBar(
        SnackBar(
          content: Text(parts.isEmpty ? 'Nothing imported' : parts.join(' · ')),
        ),
      );
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _importing = false;
        _importLabel = null;
      });
      messenger.showSnackBar(
        const SnackBar(content: Text('Could not open the photo picker')),
      );
    }
  }

  Future<void> _shareSelected(List<VaultImage> list) async {
    final messenger = ScaffoldMessenger.of(context);
    if (kIsWeb) {
      messenger.showSnackBar(
        const SnackBar(
          content: Text('Sharing is not available in this browser preview'),
        ),
      );
      return;
    }
    final selected = list.where((e) => _selected.contains(e.id)).toList();
    if (selected.isEmpty) return;
    try {
      final store = ref.read(vaultImageStoreProvider);
      final scratch = Directory(
        '${(await getTemporaryDirectory()).path}/vault-share',
      );
      if (!await scratch.exists()) await scratch.create(recursive: true);
      final files = <XFile>[];
      for (final image in selected) {
        final bytes = await store.readBytes(
          image.vaultFileName,
          trashed: image.isTrashed,
        );
        if (bytes == null) continue;
        final temp = File('${scratch.path}/${image.vaultFileName}');
        await temp.writeAsBytes(bytes, flush: true);
        files.add(XFile(temp.path, mimeType: image.mimeType));
      }
      if (files.isEmpty) {
        messenger.showSnackBar(
          const SnackBar(content: Text('Photo files are missing')),
        );
        return;
      }
      await SharePlus.instance.share(ShareParams(files: files));
      try {
        await scratch.delete(recursive: true);
      } catch (_) {}
    } catch (_) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Could not share these photos')),
      );
    }
  }

  Widget _importBanner() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.lg,
        vertical: AppSpacing.sm,
      ),
      color: context.appColors.surface,
      child: Row(
        children: [
          const SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Text(
              _importLabel ?? 'Importing…',
              style: context.type.rowSubtitle,
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _deleteDialog() async {
    final count = _selected.length;
    final confirmed = await AppConfirmationDialog.show(
      context,
      title: count == 1 ? 'Move photo to Trash?' : 'Delete $count photos?',
      message: 'They move to Trash for 30 days inside this private vault.',
      confirmLabel: 'Move to Trash',
    );
    if (!confirmed || !mounted) return;
    await ref
        .read(vaultImagesProvider.notifier)
        .moveToTrash(Set<String>.from(_selected));
    if (!mounted) return;
    setState(_selected.clear);
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('Moved to Trash')));
  }

  Future<void> _deletePermanentlyDialog() async {
    final count = _selected.length;
    final confirmed = await AppConfirmationDialog.show(
      context,
      title: count == 1 ? 'Delete forever?' : 'Delete $count forever?',
      message: 'This cannot be undone. The private copy is removed.',
      confirmLabel: 'Delete forever',
    );
    if (!confirmed || !mounted) return;
    await ref
        .read(vaultImagesProvider.notifier)
        .deletePermanently(Set<String>.from(_selected));
    if (!mounted) return;
    setState(_selected.clear);
  }

  Future<void> _restoreSelected() async {
    if (_selected.isEmpty) return;
    await ref
        .read(vaultImagesProvider.notifier)
        .restoreFromTrash(Set<String>.from(_selected));
    if (!mounted) return;
    setState(_selected.clear);
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('Restored')));
  }

  /// Opens [id]'s photos on a page of their own.
  ///
  /// A pushed route rather than the old `setState(() => _albumId = id)`: the
  /// inline swap left Back pointing at the whole Gallery page, so returning
  /// from an album left the vault. Pushing also keeps this screen — with its
  /// selected tab and scroll position — mounted underneath, so Back lands
  /// exactly where the album was opened from.
  void _openAlbum(String id, String title) {
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => VaultImagesScreen(albumId: id, albumTitle: title),
      ),
    );
  }

  Future<void> _createAlbumDialog() async {
    // One dialog at a time: a second tap on the badge (or the chooser's New
    // album row) while the first is in flight must not open a second prompt.
    if (_creatingAlbum) return;
    _creatingAlbum = true;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final name = await showDialog<String>(
        context: context,
        builder: (context) => const _AlbumNameDialog(),
      );
      if (name == null || name.trim().isEmpty || !mounted) return;
      await ref.read(vaultImagesProvider.notifier).createAlbum(name);
    } on AlbumNameException catch (error) {
      messenger.showSnackBar(SnackBar(content: Text(error.message)));
    } catch (_) {
      messenger.showSnackBar(
        const SnackBar(
          content: Text('Could not create the album. Please try again.'),
        ),
      );
    } finally {
      _creatingAlbum = false;
    }
  }

  Future<void> _addToAlbumSheet(VaultImagesState gallery) async {
    final ids = Set<String>.from(_selected);
    if (ids.isEmpty) return;
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            ListTile(
              leading: const Icon(Icons.create_new_folder_outlined),
              title: const Text('New album'),
              onTap: () => Navigator.of(context).pop('__new__'),
            ),
            for (final album in gallery.albums)
              ListTile(
                leading: const Icon(Icons.photo_album_outlined),
                title: Text(album.name),
                onTap: () => Navigator.of(context).pop(album.id),
              ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    if (picked == '__new__') {
      // The chooser already consumed `_selected` into [ids]; resolve the album
      // this run creates by set difference rather than trusting `albums.last`.
      // `albums.last` reads a notifier captured before `invalidateSelf()`
      // rebuilt the provider, so under concurrency it can point at a sibling
      // album (or a stale list) and the pictures silently land elsewhere.
      final before = Set<String>.from(
        ref.read(vaultImagesProvider).valueOrNull?.albums.map((e) => e.id) ??
            const <String>[],
      );
      await _createAlbumDialog();
      if (!mounted) return;
      final after =
          ref.read(vaultImagesProvider).valueOrNull?.albums ??
          const <VaultAlbum>[];
      VaultAlbum? created;
      for (final album in after) {
        if (!before.contains(album.id)) {
          created = album;
          break;
        }
      }
      // Dialog cancelled (or creation raced and lost): keep the selection so
      // nothing the user picked is silently dropped.
      if (created == null) return;
      await ref.read(vaultImagesProvider.notifier).addToAlbum(created.id, ids);
    } else {
      await ref.read(vaultImagesProvider.notifier).addToAlbum(picked, ids);
    }
    if (!mounted) return;
    setState(_selected.clear);
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('Added to album')));
  }

  Future<void> _showAlbumOptions(String albumId, String albumName) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              // D-119: the History screen's trash rather than Material's
              // `delete_outline`, so the album sheet deletes with the same
              // glyph as the selection bar and the viewer's Delete action.
              leading: const AppTrashIcon(),
              title: const Text('Delete album'),
              onTap: () => Navigator.of(context).pop('delete'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;
    if (action == 'delete') {
      final confirmed = await AppConfirmationDialog.show(
        context,
        title: 'Delete album?',
        message: 'Photos in this album stay in your gallery.',
        confirmLabel: 'Delete',
      );
      if (!confirmed || !mounted) return;
      await ref.read(vaultImagesProvider.notifier).deleteAlbum(albumId);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('Album deleted')));
    }
  }

  Future<void> _sortSheet() async {
    final picked = await showModalBottomSheet<VaultImageSort>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final sort in VaultImageSort.values)
              ListTile(
                title: Text(sort.label),
                onTap: () => Navigator.of(context).pop(sort),
              ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    await ref.read(vaultImagesProvider.notifier).setSort(picked);
  }

  Future<void> _showMoreSheet(VaultImagesState gallery) async {
    final action = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ListTile(
              leading: const Icon(Icons.checklist),
              title: const Text('Select photos'),
              onTap: () => Navigator.of(context).pop('select'),
            ),
            ListTile(
              leading: const Icon(Icons.sort),
              title: Text('Sort: ${gallery.sort.label}'),
              onTap: () => Navigator.of(context).pop('sort'),
            ),
            ListTile(
              leading: const Icon(Icons.add_photo_alternate_outlined),
              title: const Text('Add photos'),
              onTap: () => Navigator.of(context).pop('add'),
            ),
            ListTile(
              leading: const Icon(Icons.storage_outlined),
              title: const Text('Storage'),
              onTap: () => Navigator.of(context).pop('storage'),
            ),
          ],
        ),
      ),
    );
    if (action == null || !mounted) return;
    switch (action) {
      case 'select':
        final list = _currentList(gallery);
        if (list.isNotEmpty) _startSelection(list.first.id);
      case 'sort':
        await _sortSheet();
      case 'add':
        await _pickAndImport();
      case 'storage':
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(
                '${gallery.visible.length} photos · '
                '${formatBytes(gallery.visible.fold<int>(0, (s, e) => s + e.fileSize))}',
              ),
            ),
          );
        }
    }
  }

  /// The Albums landing view: one compact Quick Access card, then the
  /// My Albums header with a small NEW action, and either the album list or
  /// an intentional empty-state card.
  Widget _albumsList(VaultImagesState gallery) {
    Widget row(String id, String name, int count, IconData icon) {
      return SettingsRow(
        icon: icon,
        title: name,
        subtitle: '$count photos',
        onTap: () => _openAlbum(id, name),
      );
    }

    return ListView(
      padding: const EdgeInsets.only(top: AppSpacing.sm, bottom: AppSpacing.xl),
      children: [
        SettingsGroup(
          children: [
            row(
              'all',
              'All Photos',
              gallery.visible.length,
              Icons.image_outlined,
            ),
            row(
              'favorites',
              'Favorites',
              gallery.favorites.length,
              Icons.favorite_border,
            ),
            row(
              'recent',
              'Recently Added',
              gallery.inAlbum('recent').length,
              Icons.history,
            ),
          ],
        ),
        SectionHeader('My Albums', trailing: _newAlbumBadge()),
        if (gallery.albums.isEmpty)
          _emptyAlbumsCard()
        else
          SettingsGroup(
            children: [
              for (final album in gallery.albums)
                SettingsRow(
                  icon: Icons.photo_album_outlined,
                  title: album.name,
                  subtitle:
                      '${gallery.visible.where((e) => e.albumIds.contains(album.id)).length} photos',
                  onTap: () => _openAlbum(album.id, album.name),
                  onLongPress: () => _showAlbumOptions(album.id, album.name),
                ),
            ],
          ),
      ],
    );
  }

  /// Small NEW badge that opens the create-album dialog. A bordered pill
  /// rather than a filled button so it reads as a quiet action inside the
  /// section header, not as a primary call to action.
  Widget _newAlbumBadge() {
    final colors = context.appColors;
    return Semantics(
      button: true,
      label: 'New album',
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: _createAlbumDialog,
          borderRadius: BorderRadius.circular(AppRadius.iconButton),
          child: Container(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.sm,
            ),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(AppRadius.iconButton),
              border: null,
            ),
            child: Text(
              'NEW',
              style: context.type.caption.copyWith(
                color: colors.textPrimary,
                fontWeight: FontWeight.w700,
                letterSpacing: 1.2,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Empty-state card for My Albums: album glyph, headline, guidance, and a
  /// small add affordance. The whole card opens the create-album dialog so
  /// the state is a starting point rather than a dead end. It reuses
  /// [SettingsGroup.decoration] so it is the same object as the cards above
  /// it — not a card inside a card.
  Widget _emptyAlbumsCard() {
    final colors = context.appColors;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.screenHorizontal,
      ),
      child: DecoratedBox(
        decoration: SettingsGroup.decoration(context),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(AppRadius.card),
          child: Material(
            color: Colors.transparent,
            child: InkWell(
              onTap: _createAlbumDialog,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.lg,
                  vertical: AppSpacing.xl,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      width: 56,
                      height: 56,
                      decoration: BoxDecoration(
                        color: colors.surfaceSoft,
                        borderRadius: BorderRadius.circular(AppRadius.tile),
                      ),
                      child: Icon(
                        Icons.photo_album_outlined,
                        size: AppIconSize.large.value,
                        color: colors.textSecondary,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.lg),
                    Text('No albums yet', style: context.type.rowTitle),
                    const SizedBox(height: 4),
                    Text(
                      'Create your first album',
                      style: context.type.rowSubtitle,
                    ),
                    const SizedBox(height: AppSpacing.lg),
                    Container(
                      padding: const EdgeInsets.all(4),
                      decoration: BoxDecoration(
                        color: colors.surfaceSoft,
                        shape: BoxShape.circle,
                      ),
                      child: Icon(
                        Icons.add,
                        size: AppIconSize.small.value,
                        color: colors.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The **New album** prompt: a text field and Cancel/Create.
///
/// A `StatefulWidget` that owns its own [TextEditingController] rather than one
/// created in `_createAlbumDialog` and disposed the instant `showDialog`
/// returned: the dialog route is still animating out when that future
/// completes, and a rebuild during the exit transition would touch a disposed
/// controller. Here `dispose()` runs only when the route itself is gone.
///
/// **Create latches after the first press**, so a double-tap cannot pop twice
/// (which would dismiss the dialog *and* the page under it) or submit the same
/// album twice.
class _AlbumNameDialog extends StatefulWidget {
  const _AlbumNameDialog();

  @override
  State<_AlbumNameDialog> createState() => _AlbumNameDialogState();
}

class _AlbumNameDialogState extends State<_AlbumNameDialog> {
  final TextEditingController _controller = TextEditingController();
  bool _submitted = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    if (_submitted) return;
    _submitted = true;
    Navigator.of(context).pop(_controller.text.trim());
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      // Standard dialog width (like AppConfirmationDialog): the framework's
      // 40px inset keeps the popup narrow and centred instead of stretched
      // edge-to-edge.
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 20),
      title: const Text('New album'),
      content: TextField(
        controller: _controller,
        autofocus: true,
        maxLength: 40,
        // White caret and white focus underline instead of the theme's
        // orange accent — the gallery's interactive lines are white.
        cursorColor: context.appColors.textPrimary,
        decoration: InputDecoration(
          hintText: 'Album name',
          focusedBorder: UnderlineInputBorder(
            borderSide: BorderSide(color: context.appColors.textPrimary),
          ),
          enabledBorder: UnderlineInputBorder(
            borderSide: BorderSide(color: context.appColors.divider),
          ),
        ),
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        TextButton(onPressed: _submit, child: const Text('Create')),
      ],
    );
  }
}
