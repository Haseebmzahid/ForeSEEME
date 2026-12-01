import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'package:fyp_foreseeme/core/theme/foreseeme_surface.dart';
import 'package:fyp_foreseeme/core/theme/foreseeme_theme.dart';
import 'package:fyp_foreseeme/core/theme/foreseeme_tokens.dart';
import 'package:fyp_foreseeme/core/widgets/app_motion.dart';
import 'package:fyp_foreseeme/core/widgets/brand_loading.dart';
import 'package:fyp_foreseeme/core/widgets/empty_state.dart';
import 'package:fyp_foreseeme/core/widgets/error_state.dart';
import 'package:fyp_foreseeme/core/widgets/medical_disclaimer.dart';
import 'package:fyp_foreseeme/core/widgets/offline_state.dart';
import 'package:fyp_foreseeme/features/alerts/domain/models/alert_filter.dart';
import 'package:fyp_foreseeme/features/alerts/domain/models/inbox_notification.dart';
import 'package:fyp_foreseeme/features/alerts/domain/models/notification_preferences.dart';
import 'package:fyp_foreseeme/features/alerts/domain/models/user_alert.dart';
import 'package:fyp_foreseeme/features/alerts/domain/services/alert_analytics.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/alerts_providers.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/notification_inbox_providers.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/services/alert_deep_link_router.dart';
import 'package:fyp_foreseeme/features/alerts/presentation/services/alert_grouping.dart';
import 'package:fyp_foreseeme/features/risk/domain/models/risk_estimate_model.dart';
import 'package:fyp_foreseeme/features/risk/presentation/widgets/risk_visuals.dart';

/// The authenticated notification inbox, with one view of remote and local history.
class AlertInboxScreen extends ConsumerStatefulWidget {
  const AlertInboxScreen({super.key});

  @override
  ConsumerState<AlertInboxScreen> createState() => _AlertInboxScreenState();
}

class _AlertInboxScreenState extends ConsumerState<AlertInboxScreen> {
  InboxCategory _category = InboxCategory.all;
  AlertFilter _selectedFilter = AlertFilter.all;
  bool _hasRevealedOnce = false;
  List<String>? _entranceIds;
  late final Timer _clockTimer;

  @override
  void initState() {
    super.initState();
    ref.listenManual(inboxUidProvider, (_, uid) {
      if (uid != null) _capture(uid);
    }, fireImmediately: true);
    _clockTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      final uid = ref.read(inboxUidProvider);
      if (uid != null) _capture(uid);
      setState(() {});
    });
  }

  @override
  void dispose() {
    _clockTimer.cancel();
    super.dispose();
  }

  void _capture(String uid) {
    unawaited(
      ref
          .read(notificationInboxCommandsProvider)
          .capture(uid)
          .catchError((Object _) {}),
    );
  }

  bool _matchesFilter(InboxNotification item) {
    if (_category == InboxCategory.reminders) return true;
    if (_selectedFilter == AlertFilter.all) return true;
    if (_selectedFilter == AlertFilter.unread) return !item.read;
    final alert = item.alert;
    return item.type == InboxType.riskAlert &&
        alert != null &&
        _selectedFilter.matches(alert);
  }

  void _open(String uid, InboxNotification item) {
    final commands = ref.read(notificationInboxCommandsProvider);
    if (ref.read(inboxUidProvider) != uid) return;
    final markRead = commands.markRead(uid, item).catchError((Object _) {
      if (mounted && ref.read(inboxUidProvider) == uid) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Couldn’t mark this notification as read.'),
          ),
        );
      }
    });
    unawaited(markRead);
    final route = item.route;
    if (!mounted || ref.read(inboxUidProvider) != uid || route == null) return;
    final router = GoRouter.maybeOf(context);
    if (router == null) return;
    if (item.alert != null) {
      ref
          .read(alertAnalyticsProvider)
          .logAlertOpened(route: route, source: AlertOpenSource.inbox);
    }
    if (item.alert == null ||
        AlertDeepLinkRouter.shellBranchRoutes.contains(route)) {
      router.go(route);
    } else {
      unawaited(router.push<void>(route));
    }
  }

  Future<void> _markAllRead(String uid, {required bool includeLocal}) async {
    try {
      await ref
          .read(notificationInboxCommandsProvider)
          .markAllRead(uid, includeLocal: includeLocal);
      if (mounted && ref.read(inboxUidProvider) == uid) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('All alerts marked as read')),
        );
      }
    } catch (_) {
      if (mounted && ref.read(inboxUidProvider) == uid) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(
            content: Text('Couldn’t mark every notification as read.'),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = context.fsmPalette;
    final inbox = ref.watch(notificationInboxProvider);
    final uid = inbox.uid;
    final now = ref.watch(inboxClockProvider)();
    final items = inbox.items
        .where(_category.includes)
        .where(_matchesFilter)
        .toList();
    final showFilters =
        _category != InboxCategory.reminders &&
        inbox.items.any(_category.includes);
    final ids = items.map((item) => item.id).toList();
    if (items.isNotEmpty && !_hasRevealedOnce) {
      _entranceIds = ids;
      _hasRevealedOnce = true;
    } else if (!listEquals(_entranceIds, ids)) {
      _entranceIds = null;
    }
    final animateEntrance = _entranceIds != null;

    return DefaultTabController(
      length: InboxCategory.values.length,
      child: Scaffold(
        backgroundColor: palette.background,
        appBar: AppBar(
          backgroundColor: palette.background,
          elevation: 0,
          foregroundColor: palette.textPrimary,
          leading: IconButton(
            icon: const Icon(Icons.arrow_back_rounded),
            tooltip: 'Back',
            onPressed: () => context.pop(),
          ),
          title: Text('Notifications', style: context.fsmText.titleLarge),
          actions: [
            IconButton(
              icon: const Icon(Icons.done_all_rounded),
              tooltip: 'Mark all read',
              onPressed: uid != null && inbox.items.any((item) => !item.read)
                  ? () => _markAllRead(
                      uid,
                      includeLocal: inbox.items.any(
                        (item) => item.alert == null && !item.read,
                      ),
                    )
                  : null,
            ),
          ],
        ),
        body: SafeArea(
          child: Column(
            children: [
              TabBar(
                isScrollable: true,
                tabAlignment: TabAlignment.start,
                onTap: (index) => setState(() {
                  _category = InboxCategory.values[index];
                  _entranceIds = null;
                }),
                tabs: [
                  for (final category in InboxCategory.values)
                    Tab(text: category.label),
                ],
              ),
              if (showFilters)
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
                  child: _FilterChipRow(
                    selected: _selectedFilter,
                    onSelected: (filter) => setState(() {
                      _selectedFilter = filter;
                      _entranceIds = null;
                    }),
                  ),
                ),
              if (inbox.error != null && inbox.items.isNotEmpty && uid != null)
                TextButton(
                  onPressed: () =>
                      ref.read(notificationInboxCommandsProvider).refresh(uid),
                  child: const Text('Some notifications couldn’t load. Retry'),
                ),
              Expanded(
                child: KeyedSubtree(
                  key: ValueKey(uid),
                  child: AppMotion.stateSwitcher(
                    context,
                    _content(inbox, items, now, animateEntrance),
                  ),
                ),
              ),
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 4, 20, 16),
                child: MedicalDisclaimer.banner(),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _content(
    NotificationInbox inbox,
    List<InboxNotification> items,
    DateTime now,
    bool animate,
  ) {
    final uid = inbox.uid;
    if (items.isNotEmpty && uid != null) {
      return _AlertList(
        key: ValueKey(uid),
        items: items,
        now: now,
        animateEntrance: animate,
        onOpen: (item) => _open(uid, item),
      );
    }
    // A different account's outgoing list must never animate under the new
    // session. This method is only used by the account-keyed switcher below.
    if (inbox.loading) return const BrandLoading();
    final error = inbox.error;
    if (error != null && inbox.items.isEmpty) {
      void retry() {
        if (uid != null) {
          ref.read(notificationInboxCommandsProvider).refresh(uid);
        }
      }

      return isOfflineError(error)
          ? OfflineState(onRetry: retry)
          : ErrorState(
              title: "Couldn't load alerts",
              explanation: 'Please try again.',
              onRetry: retry,
            );
    }
    if (_category != InboxCategory.reminders &&
        inbox.items.any(_category.includes)) {
      return const EmptyState(
        icon: Icons.filter_alt_off_rounded,
        title: 'No alerts match this filter',
        description: 'Try a different filter to see more notifications.',
      );
    }
    return switch (_category) {
      InboxCategory.reminders => const EmptyState(
        icon: Icons.medication_outlined,
        title: 'No reminders yet',
        description:
            'Medication reminders appear here after this device receives them.',
      ),
      InboxCategory.alerts => const EmptyState(
        icon: Icons.notifications_none_rounded,
        title: 'No alerts yet',
        description: 'Alerts about risk in your city will appear here.',
      ),
      InboxCategory.all => const EmptyState(
        icon: Icons.notifications_none_rounded,
        title: 'No alerts yet',
        description:
            'Your alerts, reminders, and weekly reports will appear here.',
      ),
    };
  }
}

/// Single-select filter row: All / Unread / Low / Medium / High
/// (Sprint 6A, S6A-06, Decision 1). Client-side over the already-loaded
/// window — no new query, no new provider.
class _FilterChipRow extends StatelessWidget {
  final AlertFilter selected;
  final ValueChanged<AlertFilter> onSelected;

  const _FilterChipRow({required this.selected, required this.onSelected});

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: [
          for (final filter in AlertFilter.values)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: _FilterChip(
                label: filter == AlertFilter.all ? 'Any level' : filter.label,
                selected: filter == selected,
                onTap: () => onSelected(filter),
              ),
            ),
        ],
      ),
    );
  }
}

class _FilterChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _FilterChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = context.fsmPalette;
    return Semantics(
      button: true,
      selected: selected,
      label: '$label filter',
      onTap: onTap,
      child: ExcludeSemantics(
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(ForeSeeMeRadius.lg),
            child: Container(
              alignment: Alignment.center,
              constraints: const BoxConstraints(minHeight: 48),
              padding: const EdgeInsets.symmetric(horizontal: 16),
              decoration: BoxDecoration(
                color: selected
                    ? palette.primary.withValues(alpha: 0.15)
                    : ForeSeeMeSurface.fill(context),
                borderRadius: BorderRadius.circular(ForeSeeMeRadius.lg),
                border: Border.all(
                  color: selected
                      ? palette.primary.withValues(alpha: 0.5)
                      : ForeSeeMeSurface.stroke(context),
                ),
              ),
              child: Text(
                label,
                style: context.fsmText.bodySmall?.copyWith(
                  color: selected ? palette.primary : palette.textSecondary,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AlertList extends StatelessWidget {
  const _AlertList({
    super.key,
    required this.items,
    required this.now,
    required this.animateEntrance,
    required this.onOpen,
  });

  final List<InboxNotification> items;
  final DateTime now;
  final bool animateEntrance;
  final ValueChanged<InboxNotification> onOpen;

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    String? priorHeader;
    for (final item in items) {
      final header = inboxDateHeading(item.timestamp, now: now);
      if (header != priorHeader) rows.add(_DateHeader(text: header));
      priorHeader = header;
      rows.add(
        Padding(
          key: ValueKey(item.id),
          padding: const EdgeInsets.only(bottom: 12),
          child: _AlertTile(item: item, now: now, onTap: () => onOpen(item)),
        ),
      );
    }
    return ListView.builder(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 28),
      itemCount: rows.length,
      itemBuilder: (context, index) => animateEntrance
          ? AppReveal(delayMs: (index * 30).clamp(0, 300), child: rows[index])
          : rows[index],
    );
  }
}

/// A date-group header ("TODAY", "YESTERDAY", or an absolute date).
class _DateHeader extends StatelessWidget {
  final String text;
  const _DateHeader({required this.text});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(2, 12, 2, 8),
      child: Text(
        text.toUpperCase(),
        style: context.fsmText.labelSmall?.copyWith(
          letterSpacing: 1.2,
          color: context.fsmPalette.textTertiary,
        ),
      ),
    );
  }
}

class _AlertTile extends StatelessWidget {
  final InboxNotification item;
  final DateTime now;
  final VoidCallback onTap;

  const _AlertTile({
    required this.item,
    required this.now,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final palette = context.fsmPalette;
    final text = context.fsmText;
    final alert = item.alert;
    final appearance = item.type == InboxType.riskAlert && alert != null
        ? RiskVisuals.resolve(context, RiskLevelX.fromJson(alert.riskLevel))
        : null;
    final unread = !item.read;
    final conditionLabel = kNotificationConditionLabels[alert?.category];
    final disease = alert?.disease ?? '';
    final city = alert?.city ?? '';
    final caption = [
      if (conditionLabel != null && conditionLabel.isNotEmpty) conditionLabel,
      if (disease.isNotEmpty) disease,
    ].join(' · ');
    final snoozedUntil = item.snoozedUntil;
    final status =
        item.doseStatus ??
        (snoozedUntil != null && snoozedUntil.isAfter(now)
            ? 'Snoozed until ${TimeOfDay.fromDateTime(snoozedUntil.toLocal()).format(context)}'
            : null);
    final time = inboxTimeLabel(item.timestamp, now);
    final destination = switch (item.route) {
      '/check-in' => 'Open Check-In',
      '/adherence-history' => 'Open Adherence Journey',
      '/weekly-report' => 'Open Weekly Report',
      '/risk-map' => 'Open Risk Map',
      '/resources' => 'Open Resources',
      '/nearby-hospitals' => 'Open Nearby Hospitals',
      '/home' => 'Open Home',
      _ => 'Mark as read',
    };
    final buffer = StringBuffer();
    if (unread) buffer.write('Unread. ');
    buffer.write(
      appearance == null ? item.type.label : '${appearance.label} risk',
    );
    if (disease.isNotEmpty) buffer.write(', $disease');
    if (city.isNotEmpty) buffer.write(' in $city');
    buffer.write('. ${item.title}');
    final semanticsLabel = buffer.toString();

    return Semantics(
      button: true,
      label: semanticsLabel,
      hint: [item.body, time, ?status, destination].join('. '),
      onTap: onTap,
      child: ExcludeSemantics(
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(ForeSeeMeRadius.md),
            child: Ink(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                color: unread
                    ? appearance?.fill ??
                          palette.primary.withValues(alpha: 0.09)
                    : ForeSeeMeSurface.fill(context),
                borderRadius: BorderRadius.circular(ForeSeeMeRadius.md),
                border: Border.all(
                  color: unread
                      ? appearance?.border ?? palette.outlineVariant
                      : ForeSeeMeSurface.stroke(context),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        appearance?.icon ??
                            switch (item.type) {
                              InboxType.medicationReminder =>
                                Icons.medication_outlined,
                              InboxType.medicationInsight ||
                              InboxType.weeklyReport => Icons.insights_rounded,
                              _ => Icons.notifications_none_rounded,
                            },
                        size: 22,
                        color: appearance?.color ?? palette.primary,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              item.title,
                              style: text.bodyMedium?.copyWith(
                                color: palette.textPrimary,
                                fontWeight: unread
                                    ? FontWeight.w700
                                    : FontWeight.w600,
                                fontSize: 15,
                              ),
                            ),
                            const SizedBox(height: 4),
                            Text(
                              item.body,
                              style: text.bodyMedium?.copyWith(
                                color: palette.textSecondary,
                              ),
                            ),
                            if (caption.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                caption,
                                style: text.bodySmall?.copyWith(
                                  color: palette.textTertiary,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (unread) ...[
                        const SizedBox(width: 8),
                        Container(
                          width: 9,
                          height: 9,
                          margin: const EdgeInsets.only(top: 4),
                          decoration: BoxDecoration(
                            color: appearance?.color ?? palette.primary,
                            shape: BoxShape.circle,
                          ),
                        ),
                      ],
                    ],
                  ),
                  if (alert?.recommendation != null) ...[
                    const SizedBox(height: 12),
                    _RecommendationRow(recommendation: alert!.recommendation!),
                  ],
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      Text(
                        '${item.type.label} · $time',
                        style: text.bodySmall?.copyWith(
                          color: palette.textSecondary,
                        ),
                      ),
                      if (status != null)
                        Text(
                          status,
                          style: text.bodySmall?.copyWith(
                            color: palette.textSecondary,
                          ),
                        ),
                      if (item.route != null)
                        Text(
                          destination,
                          style: text.bodySmall?.copyWith(
                            color: palette.primary,
                          ),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The cited advisory line. The source is always shown — recommendations are
/// looked up, never generated (Rule 11).
class _RecommendationRow extends StatelessWidget {
  final AlertRecommendation recommendation;
  const _RecommendationRow({required this.recommendation});

  @override
  Widget build(BuildContext context) {
    final palette = context.fsmPalette;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: palette.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(ForeSeeMeRadius.sm),
        border: Border.all(color: palette.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            recommendation.text,
            style: context.fsmText.bodyMedium?.copyWith(
              color: palette.textPrimary,
            ),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Icon(
                Icons.verified_outlined,
                size: 13,
                color: palette.textTertiary,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  'Source: ${recommendation.source}',
                  style: context.fsmText.bodySmall?.copyWith(
                    color: palette.textTertiary,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
