import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'dart:math' as math;
import 'progress_manager.dart';

const Color kProfiteclaBlue = Color(0xFF008AD8);
const Color kTextDark = Color(0xFF333333);
const Color kTextMuted = Color(0xFF757575);

const Map<int, String> kAudienceNames = {
  1: 'Gestão e Administração',
  2: 'Desenvolvimento de Software',
  3: 'Comunicação e Marketing',
  4: 'Multimédia',
  5: 'Cozinha e Restauração',
  6: 'Turismo',
  7: 'Auxiliar de Saúde',
  8: 'Auxiliar de Farmácia',
  9: 'Secretariado Executivo',
  10: 'Comunicação e Serviço Digital',
  11: 'Professores',
};

String audienceLabel(dynamic raw) {
  final id = raw is int ? raw : int.tryParse(raw?.toString() ?? '');
  return kAudienceNames[id] ?? 'Sem Curso';
}

int _parseXp(dynamic raw) {
  if (raw is num) return raw.toInt();
  if (raw != null) return int.tryParse(raw.toString()) ?? 0;
  return 0;
}

/// Linha "crua" do ranking (pauta `user_*`), vinda de `ranking/global`
/// ou da coleção `users`. Ambas partilham o mesmo formato de `data`:
/// `{ name, xp, audience, capsuleTop, capsuleBottom, ... }`.
class _RankingRow {
  final String id;
  final Map<String, dynamic> data;

  const _RankingRow(this.id, this.data);
}

/// Repositório do ranking: cache em memória (TTL), cooldown de refresh manual
/// e deduplicação de pedidos simultâneos.
///
/// Origem dos dados (apenas leituras, nenhuma escrita):
///   1. `ranking/global`  -> 1 leitura (documento agregado com `entries`)
///   2. `users`           -> fallback (coleção inteira)
class _RankingRepository {
  _RankingRepository._();
  static final _RankingRepository instance = _RankingRepository._();

  static const Duration ttl = Duration(minutes: 5);
  static const Duration manualCooldown = Duration(seconds: 15);

  List<_RankingRow>? _cache;
  DateTime? _fetchedAt;
  DateTime? _lastManualRefresh;
  Future<List<_RankingRow>>? _inFlight;

  List<_RankingRow>? get cached => _cache;

  bool get _isFresh =>
      _cache != null &&
      _fetchedAt != null &&
      DateTime.now().difference(_fetchedAt!) < ttl;

  /// Tempo que falta até o refresh manual voltar a ser permitido.
  Duration get cooldownRemaining {
    final last = _lastManualRefresh;
    if (last == null) return Duration.zero;
    final remaining = manualCooldown - DateTime.now().difference(last);
    return remaining.isNegative ? Duration.zero : remaining;
  }

  /// Carrega o ranking.
  /// - Sem [force]: devolve a cache se ainda estiver dentro do TTL.
  /// - Com [force] (refresh manual): ignora o TTL, mas respeita o cooldown
  ///   (dentro do cooldown devolve a cache sem ir ao Firestore).
  Future<List<_RankingRow>> load({bool force = false}) {
    if (force) {
      if (cooldownRemaining > Duration.zero && _cache != null) {
        return Future.value(_cache!);
      }
      _lastManualRefresh = DateTime.now();
    } else if (_isFresh) {
      return Future.value(_cache!);
    }

    // Pedidos simultâneos partilham o mesmo Future.
    return _inFlight ??= _fetchRows().then((rows) {
      _cache = rows;
      _fetchedAt = DateTime.now();
      return rows;
    }).whenComplete(() {
      _inFlight = null;
    });
  }

  Future<List<_RankingRow>> _fetchRows() async {
    final db = FirebaseFirestore.instance;

    // 1) Tentativa principal: documento agregado (1 leitura).
    try {
      final globalSnap = await db.collection('ranking').doc('global').get();
      if (globalSnap.exists) {
        final dynamic rawEntries = globalSnap.data()?['entries'];
        if (rawEntries is List && rawEntries.isNotEmpty) {
          final List<_RankingRow> rows = [];
          for (final dynamic e in rawEntries) {
            if (e is! Map) continue;
            final Map<String, dynamic> data = Map<String, dynamic>.from(e);
            final String id = data['id']?.toString() ?? '';
            // Apenas pautas (user_<número>) entram no ranking.
            if (!id.startsWith('user_')) continue;
            rows.add(_RankingRow(id, data));
          }
          if (rows.isNotEmpty) return rows;
        }
      }
    } catch (e) {
      debugPrint('ranking/global indisponível, a usar fallback: $e');
    }

    // 2) Fallback: coleção `users`.
    final snap = await db.collection('users').get();
    final List<_RankingRow> rows = [];
    for (final doc in snap.docs) {
      if (!doc.id.startsWith('user_')) continue;
      rows.add(_RankingRow(doc.id, doc.data()));
    }
    return rows;
  }
}

/// Linha do ranking já interpretada (nome com sufixo, xp numérico, curso).
class _PlayerEntry {
  final String docId;
  final Map<String, dynamic> data;
  final String name; // já com o sufixo " (Tu)" quando é o utilizador ativo
  final int xp;
  final String role;
  final bool isUser;

  const _PlayerEntry({
    required this.docId,
    required this.data,
    required this.name,
    required this.xp,
    required this.role,
    required this.isUser,
  });
}

class EscalaScreen extends StatefulWidget {
  const EscalaScreen({super.key});

  @override
  State<EscalaScreen> createState() => _EscalaScreenState();
}

class _EscalaScreenState extends State<EscalaScreen>
    with SingleTickerProviderStateMixin {
  String _selectedCategory = 'Global';
  String? _currentPautaId;
  late AnimationController _animController;
  late Animation<double> _fadeAnim;

  final List<String> _categories = ['Global', ...kAudienceNames.values];

  final _RankingRepository _repo = _RankingRepository.instance;

  List<_RankingRow>? _rows;
  bool _loading = true;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _currentPautaId = ProgressManager().pautaDocId;
    _animController = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
    _fadeAnim = Tween<double>(begin: 0, end: 1).animate(
      CurvedAnimation(parent: _animController, curve: Curves.easeOutCubic),
    );
    _animController.forward();

    // Só recorre ao ProgressManager se a pauta ainda não estiver definida
    // (o login já fez loadUserData(pautaId: ...) e o estado está em memória).
    if (_currentPautaId == null || _currentPautaId!.isEmpty) {
      _resolverPauta();
    }

    _loadRanking();
  }

  Future<void> _resolverPauta() async {
    await ProgressManager().loadUserData();
    if (!mounted) return;
    setState(() {
      _currentPautaId = ProgressManager().pautaDocId;
    });
  }

  /// Carga normal (respeita o TTL de 5 minutos).
  Future<void> _loadRanking() async {
    // Se já há cache, mostra-a de imediato.
    final cached = _repo.cached;
    if (cached != null) {
      _rows = cached;
      _loading = false;
    }
    try {
      final rows = await _repo.load();
      if (!mounted) return;
      setState(() {
        _rows = rows;
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e;
        _loading = false;
      });
    }
  }

  /// Refresh manual (botão ou pull-to-refresh), com cooldown de 15 segundos.
  Future<void> _manualRefresh() async {
    final remaining = _repo.cooldownRemaining;
    if (remaining > Duration.zero && _repo.cached != null) {
      final secs = remaining.inSeconds + 1;
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: Text('Aguarda ${secs}s para atualizar novamente.'),
              duration: const Duration(seconds: 2),
            ),
          );
      }
      return;
    }

    try {
      final rows = await _repo.load(force: true);
      if (!mounted) return;
      setState(() {
        _rows = rows;
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      // Mantém a lista atual (se existir) e avisa do erro.
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(
          const SnackBar(content: Text('Não foi possível atualizar o ranking.')),
        );
    }
  }

  @override
  void dispose() {
    _animController.dispose();
    super.dispose();
  }

  final GlobalKey _filterButtonKey = GlobalKey();

  IconData _iconForCategory(String cat) {
    if (cat == 'Global') return Icons.public_rounded;
    if (cat == 'Gestão e Administração') return Icons.business_center_rounded;
    if (cat == 'Desenvolvimento de Software') return Icons.computer_rounded;
    if (cat == 'Comunicação e Marketing') return Icons.campaign_rounded;
    if (cat == 'Multimédia') return Icons.movie_creation_rounded;
    if (cat == 'Cozinha e Restauração') return Icons.restaurant_rounded;
    if (cat == 'Turismo') return Icons.flight_takeoff_rounded;
    if (cat == 'Auxiliar de Saúde') return Icons.health_and_safety_rounded;
    if (cat == 'Auxiliar de Farmácia') return Icons.medical_information_rounded;
    if (cat == 'Secretariado Executivo') return Icons.assignment_ind_rounded;
    if (cat == 'Comunicação e Serviço Digital') return Icons.devices_rounded;
    if (cat == 'Professores') return Icons.school_rounded;
    return Icons.group_rounded;
  }

  Widget _buildFilterButton() {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: kProfiteclaBlue.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: kProfiteclaBlue.withValues(alpha: 0.2), width: 1.5),
        boxShadow: [
          BoxShadow(color: kProfiteclaBlue.withValues(alpha: 0.05), blurRadius: 8),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.filter_alt_rounded, color: kProfiteclaBlue, size: 16),
          const SizedBox(width: 6),
          Text(
            _selectedCategory == 'Global' ? 'FILTRAR' : 'FILTRADO',
            style: const TextStyle(
              color: kProfiteclaBlue,
              fontWeight: FontWeight.w900,
              fontSize: 11,
              letterSpacing: 0.5,
            ),
          ),
        ],
      ),
    );
  }

  void _showFilterCascade(BuildContext context) {
    final RenderBox? box = _filterButtonKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;

    const double circleSize = 48;

    final Offset origin = box.localToGlobal(Offset.zero);
    final Size buttonSize = box.size;
    final Size screen = MediaQuery.of(context).size;
    final double rightInset = screen.width - (origin.dx + buttonSize.width);
    final double listTop = origin.dy + buttonSize.height + 14;

    showGeneralDialog(
      context: context,
      barrierDismissible: true,
      barrierLabel: 'Fechar filtro',
      barrierColor: Colors.black.withValues(alpha: 0.3),
      transitionDuration: const Duration(milliseconds: 450),
      pageBuilder: (dialogContext, animation, secondaryAnimation) {
        return Material(
          type: MaterialType.transparency,
          child: AnimatedBuilder(
            animation: animation,
            builder: (context, _) {
              Widget buildItem(int i) {
                final String category = _categories[i];
                final bool isSelected = _selectedCategory == category;

                final double start = i * (0.5 / _categories.length);
                final double t = Interval(start, start + 0.5, curve: Curves.easeOutBack)
                    .transform(animation.value);

                return Opacity(
                  opacity: t.clamp(0.0, 1.0),
                  child: Transform.translate(
                    offset: Offset(0, (1 - t) * -24),
                    child: Transform.scale(
                      scale: 0.6 + 0.4 * t,
                      alignment: Alignment.centerRight,
                      child: Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: GestureDetector(
                          onTap: () {
                            setState(() => _selectedCategory = category);
                            Navigator.pop(dialogContext);
                          },
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Flexible(
                                child: Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                                  decoration: BoxDecoration(
                                    color: isSelected ? kProfiteclaBlue : Colors.white,
                                    borderRadius: BorderRadius.circular(20),
                                    border: Border.all(
                                      color: isSelected ? kProfiteclaBlue : const Color(0xFFE0E0E0),
                                      width: 1.5,
                                    ),
                                    boxShadow: [
                                      BoxShadow(
                                        color: Colors.black.withValues(alpha: 0.05),
                                        blurRadius: 8,
                                        offset: const Offset(0, 4),
                                      )
                                    ],
                                  ),
                                  child: Text(
                                    category,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: isSelected ? Colors.white : kTextDark,
                                      fontWeight: isSelected ? FontWeight.w900 : FontWeight.w700,
                                      fontSize: 12,
                                    ),
                                  ),
                                ),
                              ),
                              const SizedBox(width: 12),
                              Container(
                                width: circleSize,
                                height: circleSize,
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: isSelected ? kProfiteclaBlue : Colors.white,
                                  border: Border.all(
                                    color: isSelected ? kProfiteclaBlue : const Color(0xFFE0E0E0),
                                    width: 1.5,
                                  ),
                                  boxShadow: [
                                    BoxShadow(
                                      color: isSelected
                                          ? kProfiteclaBlue.withValues(alpha: 0.3)
                                          : Colors.black.withValues(alpha: 0.05),
                                      blurRadius: 8,
                                      offset: const Offset(0, 4),
                                    ),
                                  ],
                                ),
                                child: Icon(
                                  _iconForCategory(category),
                                  size: 22,
                                  color: isSelected ? Colors.white : kTextMuted,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                );
              }

              return Stack(
                children: [
                  Positioned(
                    left: origin.dx,
                    top: origin.dy,
                    child: GestureDetector(
                      onTap: () => Navigator.pop(dialogContext),
                      child: _buildFilterButton(),
                    ),
                  ),
                  Positioned(
                    right: rightInset,
                    top: listTop,
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: screen.height - listTop - 16,
                        maxWidth: screen.width - rightInset - 16,
                      ),
                      child: SingleChildScrollView(
                        physics: const BouncingScrollPhysics(),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.end,
                          children: [
                            for (int i = 0; i < _categories.length; i++) buildItem(i),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        );
      },
    );
  }

  Widget _buildRefreshButton() {
    return IconButton(
      tooltip: 'Atualizar ranking',
      onPressed: _loading ? null : _manualRefresh,
      icon: Container(
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: kProfiteclaBlue.withValues(alpha: 0.08),
          shape: BoxShape.circle,
          border: Border.all(color: kProfiteclaBlue.withValues(alpha: 0.15)),
        ),
        child: const Icon(
          Icons.refresh_rounded,
          color: kProfiteclaBlue,
          size: 20,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final String? activePautaId = _currentPautaId ?? ProgressManager().pautaDocId;
    final int fallbackXP = ProgressManager().currentXP;

    final List<_PlayerEntry> ranking = _rows == null
        ? const <_PlayerEntry>[]
        : _computeRanking(_rows!, activePautaId, fallbackXP);

    // Posição global do utilizador (independente do filtro ativo).
    int userRank = 99;
    _PlayerEntry? ownEntry;
    if (activePautaId != null) {
      final int idx = ranking.indexWhere((e) => e.isUser);
      if (idx >= 0) {
        userRank = idx + 1;
        ownEntry = ranking[idx];
      }
    }

    return Scaffold(
      backgroundColor: Colors.white,
      body: Stack(
        children: [
          Positioned(
            top: -60,
            right: -60,
            child: _buildMolecule(kProfiteclaBlue.withValues(alpha: 0.05), 220),
          ),
          Positioned(
            bottom: 50,
            left: -70,
            child: _buildMolecule(kProfiteclaBlue.withValues(alpha: 0.08), 260),
          ),
          SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16.0,
                    vertical: 12.0,
                  ),
                  child: Row(
                    children: [
                      IconButton(
                        onPressed: () => Navigator.pop(context),
                        icon: Container(
                          padding: const EdgeInsets.all(8),
                          decoration: BoxDecoration(
                            color: kProfiteclaBlue.withValues(alpha: 0.08),
                            shape: BoxShape.circle,
                            border: Border.all(color: kProfiteclaBlue.withValues(alpha: 0.15)),
                          ),
                          child: const Icon(
                            Icons.arrow_back_rounded,
                            color: kProfiteclaBlue,
                            size: 20,
                          ),
                        ),
                      ),
                      const Spacer(),
                      _buildRefreshButton(),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 24.0),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      const Text(
                        'Ranking Profitecla',
                        style: TextStyle(
                          fontSize: 24,
                          fontWeight: FontWeight.w900,
                          color: kTextDark,
                          letterSpacing: -0.5,
                        ),
                      ),
                      GestureDetector(
                        key: _filterButtonKey,
                        onTap: () => _showFilterCascade(context),
                        child: _buildFilterButton(),
                      ),
                    ],
                  ),
                ),
                if (_selectedCategory != 'Global')
                  Padding(
                    padding: const EdgeInsets.only(left: 24.0, top: 12.0, bottom: 4.0),
                    child: Row(
                      children: [
                        const Icon(Icons.subdirectory_arrow_right_rounded, color: kTextMuted, size: 14),
                        const SizedBox(width: 8),
                        Text(
                          _selectedCategory.toUpperCase(),
                          style: const TextStyle(
                            color: kTextMuted,
                            fontSize: 10,
                            fontWeight: FontWeight.w900,
                            letterSpacing: 1.5,
                          ),
                        ),
                      ],
                    ),
                  )
                else
                  const SizedBox(height: 16),
                // LISTA + BARRA INFERIOR: ambas alimentadas pelo mesmo ranking em memória.
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: _buildRankingList(ranking)),
                      _buildBottomBar(
                        userRank: userRank,
                        ownEntry: ownEntry,
                        fallbackXP: fallbackXP,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// Converte as linhas cruas em entradas do ranking, aplica a sobreposição
  /// local do progresso do utilizador (`_mergeOwnProgress`) e ordena por xp (desc).
  List<_PlayerEntry> _computeRanking(
    List<_RankingRow> rows,
    String? activePautaId,
    int fallbackXP,
  ) {
    final List<_PlayerEntry> list = [];
    bool ownFound = false;

    for (final row in rows) {
      final bool isCurrentUser = activePautaId != null && row.id == activePautaId;
      if (isCurrentUser) ownFound = true;

      final Map<String, dynamic> data = isCurrentUser
          ? _mergeOwnProgress(row.data, fallbackXP)
          : row.data;

      list.add(_toEntry(row.id, data, isCurrentUser));
    }

    // O agregado pode estar desatualizado (ex.: aluno novo): garante que o
    // utilizador ativo aparece sempre, com os dados locais.
    if (!ownFound && activePautaId != null && activePautaId.startsWith('user_')) {
      final data = _mergeOwnProgress(const <String, dynamic>{}, fallbackXP);
      list.add(_toEntry(activePautaId, data, true));
    }

    list.sort((a, b) => b.xp.compareTo(a.xp));
    return list;
  }

  /// Sobrepõe o progresso local (mais recente) aos dados vindos do Firestore/cache.
  Map<String, dynamic> _mergeOwnProgress(Map<String, dynamic> remote, int localXP) {
    final Map<String, dynamic> merged = Map<String, dynamic>.from(remote);
    final int remoteXP = _parseXp(remote['xp']);
    merged['xp'] = math.max(remoteXP, localXP);
    if (merged['name'] == null) {
      merged['name'] = FirebaseAuth.instance.currentUser?.displayName ?? 'Aluno/a';
    }
    return merged;
  }

  _PlayerEntry _toEntry(String id, Map<String, dynamic> data, bool isCurrentUser) {
    final String name = data['name']?.toString() ?? 'Aluno/a';
    final String role = data['audience'] != null
        ? audienceLabel(data['audience'])
        : (data['role']?.toString() ?? 'Sem Curso');

    return _PlayerEntry(
      docId: id,
      data: data,
      name: isCurrentUser ? '$name (Tu)' : name,
      xp: _parseXp(data['xp']),
      role: role,
      isUser: isCurrentUser,
    );
  }

  Widget _buildRankingList(List<_PlayerEntry> ranking) {
    if (_loading && _rows == null) {
      return const Center(
        child: CircularProgressIndicator(color: kProfiteclaBlue),
      );
    }

    if (_error != null && _rows == null) {
      return RefreshIndicator(
        color: kProfiteclaBlue,
        onRefresh: _manualRefresh,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: [
            const SizedBox(height: 120),
            Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: Text(
                  'Erro ao carregar escala: $_error',
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: kTextMuted),
                ),
              ),
            ),
          ],
        ),
      );
    }

    final List<_PlayerEntry> filtered = _selectedCategory == 'Global'
        ? ranking
        : ranking.where((p) => p.role == _selectedCategory).toList();

    if (filtered.isEmpty) {
      return RefreshIndicator(
        color: kProfiteclaBlue,
        onRefresh: _manualRefresh,
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: const [
            SizedBox(height: 120),
            Center(
              child: Text(
                'Ainda não há pontuações nesta categoria.',
                style: TextStyle(
                  color: kTextMuted,
                  fontSize: 13,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return FadeTransition(
      opacity: _fadeAnim,
      child: RefreshIndicator(
        color: kProfiteclaBlue,
        onRefresh: _manualRefresh,
        child: ListView.builder(
          physics: const AlwaysScrollableScrollPhysics(
            parent: BouncingScrollPhysics(),
          ),
          padding: const EdgeInsets.symmetric(
            horizontal: 24.0,
            vertical: 8.0,
          ),
          itemCount: filtered.length,
          itemBuilder: (context, index) {
            final _PlayerEntry player = filtered[index];
            return Padding(
              padding: const EdgeInsets.only(bottom: 12.0),
              child: _buildRankCard(
                rank: index + 1,
                name: player.name,
                xp: player.xp,
                role: player.role,
                isUser: player.isUser,
                capsuleTop: _asInt(player.data['capsuleTop']),
                capsuleBottom: _asInt(player.data['capsuleBottom']),
              ),
            );
          },
        ),
      ),
    );
  }

  int? _asInt(dynamic v) {
    if (v is num) return v.toInt();
    return null;
  }

  // BARRA INFERIOR (A TUA POSIÇÃO)
  Widget _buildBottomBar({
    required int userRank,
    required _PlayerEntry? ownEntry,
    required int fallbackXP,
  }) {
    final Widget ownCard = _buildOwnCard(
      userData: ownEntry?.data,
      rank: userRank,
      fallbackXP: fallbackXP,
    );

    return Container(
      padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
      decoration: BoxDecoration(
        color: Colors.white,
        border: const Border(
          top: BorderSide(color: Color(0xFFE0E0E0)),
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.05),
            blurRadius: 20,
            offset: const Offset(0, -5),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'A TUA POSIÇÃO NO RANKING',
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w900,
              color: kProfiteclaBlue,
              letterSpacing: 1.5,
            ),
          ),
          const SizedBox(height: 10),
          ownCard,
        ],
      ),
    );
  }

  Widget _buildOwnCard({
    required Map<String, dynamic>? userData,
    required int rank,
    required int fallbackXP,
  }) {
    String dynamicName = FirebaseAuth.instance.currentUser?.displayName ?? 'Aluno/a';
    String dynamicRole = 'Sem Curso';
    int dynamicXP = fallbackXP;

    if (userData != null) {
      if (userData['name'] != null) {
        dynamicName = userData['name'].toString();
      }
      if (userData['xp'] is num) {
        dynamicXP = (userData['xp'] as num).toInt();
      }
      if (userData['audience'] != null) {
        dynamicRole = audienceLabel(userData['audience']);
      } else if (userData['role'] != null) {
        dynamicRole = userData['role'].toString();
      }
    }

    return _buildRankCard(
      rank: rank,
      name: '$dynamicName (Tu)',
      xp: dynamicXP,
      role: dynamicRole,
      isUser: true,
      capsuleTop: _asInt(userData?['capsuleTop']),
      capsuleBottom: _asInt(userData?['capsuleBottom']),
    );
  }

  Widget _buildMolecule(Color color, double size) {
    return Transform.rotate(
      angle: math.pi / 4,
      child: Container(
        width: size,
        height: size,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(size / 3),
          border: Border.all(color: color, width: 4),
        ),
        child: Center(
          child: Container(
            width: size / 2,
            height: size / 2,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(color: color, width: 4),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildRankCard({
    required int rank,
    required String name,
    required int xp,
    required String role,
    bool isUser = false,
    int? capsuleTop,
    int? capsuleBottom,
  }) {
    Color getRankColor(int r) {
      if (r == 1) return const Color(0xFFFFD700);
      if (r == 2) return const Color(0xFF9E9E9E);
      if (r == 3) return const Color(0xFFCD7F32);
      return kProfiteclaBlue;
    }

    final Color rankColor = getRankColor(rank);
    final Color topColor = capsuleTop != null ? Color(capsuleTop) : kProfiteclaBlue;
    final Color bottomColor = capsuleBottom != null ? Color(capsuleBottom) : const Color(0xFF005C9E);

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      decoration: BoxDecoration(
        color: isUser
            ? kProfiteclaBlue.withValues(alpha: 0.05)
            : Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(
          color: isUser
              ? kProfiteclaBlue.withValues(alpha: 0.3)
              : const Color(0xFFE0E0E0),
          width: isUser ? 1.5 : 1.0,
        ),
        boxShadow: [
          BoxShadow(
            color: isUser
                ? kProfiteclaBlue.withValues(alpha: 0.1)
                : Colors.black.withValues(alpha: 0.03),
            blurRadius: 15,
            offset: const Offset(0, 5),
          ),
        ],
      ),
      child: Row(
        children: [
          Container(
            width: 42,
            height: 56,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(21),
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [topColor, bottomColor],
                stops: const [0.5, 0.5],
              ),
              border: Border.all(
                color: Colors.white.withValues(alpha: 0.5),
                width: 2,
              ),
              boxShadow: [
                BoxShadow(
                  color: bottomColor.withValues(alpha: 0.3),
                  blurRadius: 8,
                  offset: const Offset(0, 4),
                ),
              ],
            ),
            child: Center(
              child: Text(
                '#$rank',
                style: const TextStyle(
                  color: Colors.white,
                  fontWeight: FontWeight.w900,
                  fontSize: 13,
                  shadows: [
                    Shadow(color: Colors.black54, blurRadius: 3, offset: Offset(0, 1)),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  name,
                  style: TextStyle(
                    fontWeight: isUser ? FontWeight.w900 : FontWeight.w800,
                    fontSize: 15,
                    color: isUser ? kProfiteclaBlue : kTextDark,
                    letterSpacing: 0.3,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  role.toUpperCase(),
                  style: const TextStyle(
                    fontSize: 10,
                    fontWeight: FontWeight.w800,
                    color: kTextMuted,
                    letterSpacing: 0.8,
                  ),
                ),
              ],
            ),
          ),
          Text(
            '$xp mg',
            style: TextStyle(
              fontWeight: FontWeight.w900,
              color: rankColor,
              fontSize: 15,
            ),
          ),
        ],
      ),
    );
  }
}
