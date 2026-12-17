// ignore_for_file: deprecated_member_use

import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../db/app_db.dart';
import '../export/export_service.dart';
import '../import/ass_parser.dart';
import '../settings/settings_service.dart';
import 'package:uuid/uuid.dart';

class ProjectSummary {
  ProjectSummary({
    required this.projectId,
    required this.title,
    required this.folder,
    required this.updatedAtMs,
    required this.currentIndex,
    required this.total,
    required this.reviewed,
  });

  final String projectId;
  final String title;
  final String folder;
  final int updatedAtMs;
  final int currentIndex;
  final int total;
  final int reviewed;
}

class MetricsSnapshot {
  MetricsSnapshot({
    required this.total,
    required this.reviewed,
    required this.bySource,
    required this.historicalReviewed,
    required this.historicalBySource,
    required this.doubtCount,
  });

  final int total;
  final int reviewed;
  final Map<String, int> bySource;
  final int historicalReviewed;
  final Map<String, int> historicalBySource;
  final int doubtCount;
}

class SessionDurationSummary {
  SessionDurationSummary({required this.totalMs, required this.byPlatform});
  final int totalMs;
  final Map<String, int> byPlatform;
}

class LineTiming {
  LineTiming({
    required this.lineId,
    required this.dialogueIndex,
    required this.startMs,
    required this.endMs,
    this.selectedText,
    this.sourceText,
    required this.originalText,
  });

  final String lineId;
  final int dialogueIndex;
  final int startMs;
  final int endMs;
  final String? selectedText;
  final String? sourceText;
  final String originalText;
}

class ReviewService {
  ReviewService(this.db);

  final AppDatabase db;

  Stream<Project> watchProject(String projectId) {
    return (db.select(
      db.projects,
    )..where((t) => t.projectId.equals(projectId))).watchSingle();
  }

  Stream<List<ProjectSummary>> watchProjectSummaries() {
    final q = db.customSelect(
      '''
      SELECT
        p.project_id as projectId,
        p.title as title,
        p.folder as folder,
        p.archived as archived,
        p.updated_at_ms as updatedAtMs,
        p.current_index as currentIndex,
        (SELECT COUNT(*) FROM subtitle_lines s WHERE s.project_id = p.project_id) as total,
        (SELECT COUNT(*) FROM subtitle_lines s WHERE s.project_id = p.project_id AND s.reviewed = 1) as reviewed
      FROM projects p
      WHERE p.archived = 0
      ORDER BY p.updated_at_ms DESC
      ''',
      readsFrom: {db.projects, db.subtitleLines},
    );

    return q.watch().map((rows) {
      return rows.map((r) {
        return ProjectSummary(
          projectId: r.read<String>('projectId'),
          title: r.read<String>('title'),
          folder: r.read<String>('folder'),
          // archived excluded in WHERE
          updatedAtMs: r.read<int>('updatedAtMs'),
          currentIndex: r.read<int>('currentIndex'),
          total: r.read<int>('total'),
          reviewed: r.read<int>('reviewed'),
        );
      }).toList();
    });
  }

  Future<void> deleteProject(String projectId) async {
    await (db.delete(
      db.selectionEvents,
    )..where((t) => t.projectId.equals(projectId))).go();
    await (db.delete(
      db.subtitleLines,
    )..where((t) => t.projectId.equals(projectId))).go();
    await (db.delete(
      db.projectFiles,
    )..where((t) => t.projectId.equals(projectId))).go();
    await (db.delete(
      db.projects,
    )..where((t) => t.projectId.equals(projectId))).go();
    await SettingsService.instance.markProjectDeleted(projectId);
    await SettingsService.instance.clearProjectExportMetadata(projectId);
  }

  Future<void> archiveProject(String projectId) async {
    final project = await (db.select(
      db.projects,
    )..where((t) => t.projectId.equals(projectId))).getSingleOrNull();
    final files = await (db.select(
      db.projectFiles,
    )..where((t) => t.projectId.equals(projectId))).get();

    // Borra ficheros locales grandes.
    Future<void> deleteIfLocal(String path) async {
      if (path.isEmpty) return;
      if (path.startsWith('http://') || path.startsWith('https://')) return;
      try {
        final f = File(path);
        if (await f.exists()) {
          await f.delete();
        }
      } catch (_) {}
    }

    for (final f in files) {
      await deleteIfLocal(f.assPath);
    }
    if (project != null) {
      await deleteIfLocal(project.baseAssPath);
    }

    await (db.delete(
      db.projectFiles,
    )..where((t) => t.projectId.equals(projectId))).go();
    final now = DateTime.now().millisecondsSinceEpoch;
    await (db.update(
      db.projects,
    )..where((t) => t.projectId.equals(projectId))).write(
      ProjectsCompanion(
        archived: const Value(true),
        baseAssPath: const Value(''),
        updatedAtMs: Value(now),
      ),
    );
  }

  Stream<int> watchTotalLines(String projectId) {
    final q = db.customSelect(
      'SELECT COUNT(*) as c FROM subtitle_lines WHERE project_id = ?',
      variables: [Variable<String>(projectId)],
      readsFrom: {db.subtitleLines},
    );
    return q.watchSingle().map((r) => r.read<int>('c'));
  }

  Stream<int> watchReviewedLines(String projectId) {
    final q = db.customSelect(
      'SELECT COUNT(*) as c FROM subtitle_lines WHERE project_id = ? AND reviewed = 1',
      variables: [Variable<String>(projectId)],
      readsFrom: {db.subtitleLines},
    );
    return q.watchSingle().map((r) => r.read<int>('c'));
  }

  Stream<SubtitleLine> watchLine(String projectId, int dialogueIndex) {
    return (db.select(db.subtitleLines)..where(
          (t) =>
              t.projectId.equals(projectId) &
              t.dialogueIndex.equals(dialogueIndex),
        ))
        .watchSingle();
  }

  Stream<List<SubtitleLine>> watchAllLines(String projectId) {
    return (db.select(db.subtitleLines)
          ..where((t) => t.projectId.equals(projectId))
          ..orderBy([(t) => OrderingTerm(expression: t.startMs)]))
        .watch();
  }

  Future<void> setCurrentIndex(String projectId, int idx) async {
    await (db.update(
      db.projects,
    )..where((t) => t.projectId.equals(projectId))).write(
      ProjectsCompanion(
        currentIndex: Value(idx),
        updatedAtMs: Value(DateTime.now().millisecondsSinceEpoch),
      ),
    );
  }

  Future<void> setAutoPlayLine(String projectId, bool enabled) async {
    await (db.update(
      db.projects,
    )..where((t) => t.projectId.equals(projectId))).write(
      ProjectsCompanion(
        autoPlayLine: Value(enabled),
        updatedAtMs: Value(DateTime.now().millisecondsSinceEpoch),
      ),
    );
  }

  Future<void> setProjectFolder(String projectId, String folder) async {
    await (db.update(
      db.projects,
    )..where((t) => t.projectId.equals(projectId))).write(
      ProjectsCompanion(
        folder: Value(folder),
        updatedAtMs: Value(DateTime.now().millisecondsSinceEpoch),
      ),
    );
  }

  Future<void> renameProject(String projectId, String title) async {
    await (db.update(
      db.projects,
    )..where((t) => t.projectId.equals(projectId))).write(
      ProjectsCompanion(
        title: Value(title),
        updatedAtMs: Value(DateTime.now().millisecondsSinceEpoch),
      ),
    );
  }

  Future<void> renameFolder(String from, String to) async {
    final target = to.trim();
    await (db.update(db.projects)..where((t) => t.folder.equals(from))).write(
      ProjectsCompanion(
        folder: Value(target),
        updatedAtMs: Value(DateTime.now().millisecondsSinceEpoch),
      ),
    );
  }

  Future<void> chooseCandidate({
    required String projectId,
    required String lineId,
    required String source,
    required String text,
    required String method,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;

    await db.transaction(() async {
      await (db.update(
        db.subtitleLines,
      )..where((t) => t.lineId.equals(lineId))).write(
        SubtitleLinesCompanion(
          selectedSource: Value(source),
          selectedText: Value(text),
          reviewed: const Value(true),
          updatedAtMs: Value(now),
        ),
      );

      await db
          .into(db.selectionEvents)
          .insert(
            SelectionEventsCompanion.insert(
              projectId: projectId,
              lineId: lineId,
              chosenSource: source,
              chosenText: text,
              atMs: now,
              method: method,
            ),
          );

      await (db.update(db.projects)
            ..where((t) => t.projectId.equals(projectId)))
          .write(ProjectsCompanion(updatedAtMs: Value(now)));
    });
  }

  Future<void> setVoiceText(String lineId, String? text) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await (db.update(
      db.subtitleLines,
    )..where((t) => t.lineId.equals(lineId))).write(
      SubtitleLinesCompanion(candVoice: Value(text), updatedAtMs: Value(now)),
    );
    await _touchProjectByLine(lineId, now);
  }

  Future<void> toggleDoubt(String lineId, bool value) =>
      db.transaction(() async {
        final existing = await (db.select(
          db.subtitleLines,
        )..where((t) => t.lineId.equals(lineId))).getSingleOrNull();
        if (existing == null) return;

        String prefix = existing.dialoguePrefix;
        if (value) {
          // Dialogue -> Comment para marcar duda.
          if (prefix.startsWith('Dialogue:')) {
            prefix = prefix.replaceFirst('Dialogue:', 'Comment:');
          } else if (!prefix.startsWith('Comment:')) {
            prefix = 'Comment:${prefix.split(':').skip(1).join(':')}';
          }
        } else {
          // Comment -> Dialogue para limpiar duda.
          if (prefix.startsWith('Comment:')) {
            prefix = prefix.replaceFirst('Comment:', 'Dialogue:');
          } else if (!prefix.startsWith('Dialogue:')) {
            prefix = 'Dialogue:${prefix.split(':').skip(1).join(':')}';
          }
        }

        final now = DateTime.now().millisecondsSinceEpoch;
        await (db.update(
          db.subtitleLines,
        )..where((t) => t.lineId.equals(lineId))).write(
          SubtitleLinesCompanion(
            doubt: Value(value),
            dialoguePrefix: Value(prefix),
            updatedAtMs: Value(now),
          ),
        );
        await _touchProjectByLine(lineId, now);
      });

  Future<void> setReviewNote(String lineId, String note) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    await (db.update(
      db.subtitleLines,
    )..where((t) => t.lineId.equals(lineId))).write(
      SubtitleLinesCompanion(reviewNote: Value(note), updatedAtMs: Value(now)),
    );
    await _touchProjectByLine(lineId, now);
  }

  Future<void> setCandidateText({
    required String lineId,
    required String source,
    required String text,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final trimmed = text.trim();
    SubtitleLinesCompanion data = SubtitleLinesCompanion(
      updatedAtMs: Value(now),
    );
    switch (source.toLowerCase()) {
      case 'final':
        data = data.copyWith(candFinal: Value(trimmed));
        break;
      case 'gpt':
        data = data.copyWith(candGpt: Value(trimmed));
        break;
      case 'claude':
        data = data.copyWith(candClaude: Value(trimmed));
        break;
      case 'gemini':
        data = data.copyWith(candGemini: Value(trimmed));
        break;
      case 'deepseek':
        data = data.copyWith(candDeepseek: Value(trimmed));
        break;
      case 'voice':
        data = data.copyWith(candVoice: Value(trimmed));
        break;
      default:
        return;
    }
    await (db.update(
      db.subtitleLines,
    )..where((t) => t.lineId.equals(lineId))).write(data);
    await _touchProjectByLine(lineId, now);
  }

  Stream<List<String>> watchActorNames(String projectId) {
    final query = db.selectOnly(db.subtitleLines, distinct: true)
      ..addColumns([db.subtitleLines.name])
      ..where(db.subtitleLines.projectId.equals(projectId));
    return query
        .watch()
        .map((rows) {
          final names =
              rows
                  .map(
                    (row) =>
                        _normalizeActorName(row.read(db.subtitleLines.name)),
                  )
                  .whereType<String>()
                  .toSet()
                  .toList()
                ..sort();
          return names;
        })
        .distinct(
          (a, b) =>
              a.length == b.length &&
              Iterable<int>.generate(a.length).every((i) => a[i] == b[i]),
        );
  }

  Future<void> setActorName(String lineId, String? actor) =>
      db.transaction(() async {
        final row = await (db.select(
          db.subtitleLines,
        )..where((t) => t.lineId.equals(lineId))).getSingleOrNull();
        if (row == null) return;

        final now = DateTime.now().millisecondsSinceEpoch;
        final normalizedActor = _normalizeActorName(actor);
        final updatedPrefix = _replaceActorInDialoguePrefix(
          row.dialoguePrefix,
          normalizedActor ?? '',
        );

        await (db.update(
          db.subtitleLines,
        )..where((t) => t.lineId.equals(lineId))).write(
          SubtitleLinesCompanion(
            name: Value(normalizedActor),
            dialoguePrefix: Value(updatedPrefix),
            updatedAtMs: Value(now),
          ),
        );
        await _touchProjectByLine(lineId, now);
      });

  Future<String?> getVideoPath(String projectId) async {
    final row =
        await (db.select(db.projectFiles)..where(
              (t) => t.projectId.equals(projectId) & t.engine.equals('video'),
            ))
            .getSingleOrNull();
    return row?.assPath;
  }

  Future<List<String>> loadAsrPrompts(String projectId) async {
    final row =
        await (db.select(db.projectFiles)..where(
              (t) => t.projectId.equals(projectId) & t.engine.equals('asr'),
            ))
            .getSingleOrNull();
    var path = row?.assPath;
    if (path == null || path.isEmpty) {
      final project = await (db.select(
        db.projects,
      )..where((t) => t.projectId.equals(projectId))).getSingleOrNull();
      path = project?.baseAssPath;
    }
    // The file is already identified by its project_files.engine == 'asr'.
    // CloudSync materializes remote ASR files as `asr.ass`, so requiring the
    // original `_asr` filename makes all prompts appear empty on mobile.
    if (path == null || path.isEmpty) {
      return const [];
    }
    final file = File(path);
    if (!await file.exists()) return const [];
    final dialogues = AssParser.parseAssLines(
      await file.readAsLines(),
    ).dialogues.where((d) => !AssParser.isCartel(d)).toList();
    final lines =
        await (db.select(db.subtitleLines)
              ..where((t) => t.projectId.equals(projectId))
              ..orderBy([(t) => OrderingTerm.asc(t.dialogueIndex)]))
            .get();
    if (lines.isEmpty) return const [];
    final prompts = List.filled(lines.last.dialogueIndex + 1, '');
    final byTime = <(int, int), List<ParsedDialogue>>{};
    final linesByTime = <(int, int), List<SubtitleLine>>{};
    for (final d in dialogues) {
      (byTime[(d.startMs, d.endMs)] ??= []).add(d);
    }
    for (final line in lines) {
      (linesByTime[(line.startMs, line.endMs)] ??= []).add(line);
    }

    String source(String text) => text
        .replaceAll(RegExp(r'\{[^}]*\}'), '')
        .replaceAll(r'\N', ' ')
        .replaceAll(r'\n', ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();

    void assign(SubtitleLine line, ParsedDialogue d) {
      final groups = RegExp(r'\{([^}]*)\}')
          .allMatches(d.text)
          .map((m) => (m.group(1) ?? '').trim())
          // Formatting overrides are not romanization/prompt annotations.
          // Keep empty annotation slots so an empty romanization cannot shift
          // the explanatory prompt into the first slot.
          .where((value) => !value.startsWith(r'\'))
          .toList();
      if (groups.length <= 1) return;

      // Los prompts explicativos se generan en una sola línea usando la
      // secuencia literal ASS "\\N". Flutter solo hace un salto si recibe
      // el carácter de nueva línea real.
      prompts[line.dialogueIndex] = groups[1]
          .replaceAll(r'\N', '\n')
          .replaceAll(r'\n', '\n');
    }

    for (final entry in linesByTime.entries) {
      final pending = List.of(entry.value);
      final candidates = List.of(byTime[entry.key] ?? <ParsedDialogue>[]);

      // Simultaneous subtitles can share both timestamps. Resolve unique text
      // matches first, then unique speaker/style/effect matches, before using
      // occurrence order for otherwise indistinguishable, equally sized groups.
      void matchUnique(
        Object Function(SubtitleLine) lineKey,
        Object Function(ParsedDialogue) dialogueKey,
      ) {
        for (final line in List.of(pending)) {
          final key = lineKey(line);
          if (pending.where((l) => lineKey(l) == key).length != 1) continue;
          final matches = candidates
              .where((d) => dialogueKey(d) == key)
              .toList();
          if (matches.length != 1) continue;
          assign(line, matches.single);
          pending.remove(line);
          candidates.remove(matches.single);
        }
      }

      matchUnique((l) => source(l.originalText), (d) => source(d.text));
      matchUnique(
        (l) => (l.style, l.name, l.effect),
        (d) => (d.style, d.name, d.effect),
      );
      if (pending.length == candidates.length) {
        for (var i = 0; i < pending.length; i++) {
          assign(pending[i], candidates[i]);
        }
      }
    }
    return prompts;
  }

  Future<void> attachVideo({
    required String projectId,
    required String sourcePath,
  }) async {
    final supportDir = await getApplicationSupportDirectory();
    final projDir = Directory(p.join(supportDir.path, 'voicex', projectId));
    await projDir.create(recursive: true);

    final ext = p.extension(sourcePath);
    final dst = p.join(projDir.path, 'video${ext.isNotEmpty ? ext : '.mp4'}');
    await File(sourcePath).copy(dst);

    final now = DateTime.now().millisecondsSinceEpoch;
    final existing =
        await (db.select(db.projectFiles)..where(
              (t) => t.projectId.equals(projectId) & t.engine.equals('video'),
            ))
            .getSingleOrNull();

    Future<void> deleteIfLocal(String path) async {
      if (path.isEmpty) return;
      if (path.startsWith('http://') || path.startsWith('https://')) return;
      if (path == dst) return;
      try {
        final f = File(path);
        if (await f.exists()) {
          await f.delete();
        }
      } catch (_) {}
    }

    if (existing != null) {
      await deleteIfLocal(existing.assPath);
      await (db.update(
        db.projectFiles,
      )..where((t) => t.fileId.equals(existing.fileId))).write(
        ProjectFilesCompanion(assPath: Value(dst), importedAtMs: Value(now)),
      );
    } else {
      await db
          .into(db.projectFiles)
          .insert(
            ProjectFilesCompanion.insert(
              fileId: const Uuid().v4(),
              projectId: projectId,
              engine: 'video',
              assPath: dst,
              importedAtMs: now,
              dialogueCount: const Value(0),
              unmatchedCount: const Value(0),
            ),
          );
    }

    await (db.update(db.projects)..where((t) => t.projectId.equals(projectId)))
        .write(ProjectsCompanion(updatedAtMs: Value(now)));
  }

  Future<int?> findNextUnreviewed(String projectId, int fromIndex) async {
    final row =
        await (db.select(db.subtitleLines)
              ..where(
                (t) =>
                    t.projectId.equals(projectId) &
                    t.dialogueIndex.isBiggerThanValue(fromIndex) &
                    t.reviewed.equals(false),
              )
              ..orderBy([(t) => OrderingTerm(expression: t.dialogueIndex)])
              ..limit(1))
            .getSingleOrNull();
    return row?.dialogueIndex;
  }

  Future<int?> findNextDoubt(String projectId, int fromIndex) async {
    final row =
        await (db.select(db.subtitleLines)
              ..where(
                (t) =>
                    t.projectId.equals(projectId) &
                    t.dialogueIndex.isBiggerThanValue(fromIndex) &
                    t.doubt.equals(true),
              )
              ..orderBy([(t) => OrderingTerm(expression: t.dialogueIndex)])
              ..limit(1))
            .getSingleOrNull();
    return row?.dialogueIndex;
  }

  Stream<MetricsSnapshot> watchMetrics(String projectId) {
    final controller = StreamController<MetricsSnapshot>();

    int total = 0;
    int reviewed = 0;
    int doubtCount = 0;
    Map<String, int> bySource = {};
    int historicalReviewed = 0;
    Map<String, int> historicalBySource = {};

    void emit() {
      controller.add(
        MetricsSnapshot(
          total: total,
          reviewed: reviewed,
          bySource: bySource,
          historicalReviewed: historicalReviewed,
          historicalBySource: historicalBySource,
          doubtCount: doubtCount,
        ),
      );
    }

    final subBase = db
        .customSelect(
          '''
          SELECT
            (SELECT COUNT(*) FROM subtitle_lines s WHERE s.project_id = ?) as total,
            (SELECT COUNT(*) FROM subtitle_lines s WHERE s.project_id = ? AND s.reviewed = 1) as reviewed,
            (SELECT COUNT(*) FROM subtitle_lines s WHERE s.project_id = ? AND s.doubt = 1) as doubtCount
          ''',
          variables: [
            Variable(projectId),
            Variable(projectId),
            Variable(projectId),
          ],
          readsFrom: {db.subtitleLines},
        )
        .watchSingle()
        .listen((r) {
          total = r.read<int>('total');
          reviewed = r.read<int>('reviewed');
          doubtCount = r.read<int>('doubtCount');
          emit();
        });

    final subBySource = db
        .customSelect(
          '''
          SELECT selected_source as src, COUNT(*) as c
          FROM subtitle_lines
          WHERE project_id = ? AND reviewed = 1 AND selected_source IS NOT NULL
          GROUP BY selected_source
          ''',
          variables: [Variable(projectId)],
          readsFrom: {db.subtitleLines},
        )
        .watch()
        .listen((rows) {
          final map = <String, int>{};
          for (final r in rows) {
            final src = (r.read<String?>('src') ?? 'other').toLowerCase();
            final c = r.read<int>('c');
            if (src == 'final' ||
                src == 'gpt' ||
                src == 'claude' ||
                src == 'gemini' ||
                src == 'deepseek' ||
                src == 'voice') {
              map[src] = c;
            } else {
              map['other'] = (map['other'] ?? 0) + c;
            }
          }
          bySource = map;
          emit();
        });

    final subHistorical = db
        .customSelect(
          '''
          SELECT selected_source as src, COUNT(*) as c
          FROM subtitle_lines
          WHERE reviewed = 1 AND selected_source IS NOT NULL
          GROUP BY selected_source
          ''',
          readsFrom: {db.subtitleLines},
        )
        .watch()
        .listen((rows) {
          final map = <String, int>{};
          var totalCount = 0;
          for (final r in rows) {
            final src = (r.read<String?>('src') ?? 'other').toLowerCase();
            final c = r.read<int>('c');
            totalCount += c;
            if (src == 'final' ||
                src == 'gpt' ||
                src == 'claude' ||
                src == 'gemini' ||
                src == 'deepseek' ||
                src == 'voice') {
              map[src] = c;
            } else {
              map['other'] = (map['other'] ?? 0) + c;
            }
          }
          historicalReviewed = totalCount;
          historicalBySource = map;
          emit();
        });

    controller.onCancel = () async {
      await subBase.cancel();
      await subBySource.cancel();
      await subHistorical.cancel();
    };

    return controller.stream;
  }

  Future<void> exportAndShareProject(
    BuildContext context, {
    required String projectId,
  }) async {
    try {
      final exp = ExportService(db);
      final xfile = await exp.exportCleanAssXFile(projectId);
      if (Platform.isWindows) {
        final exportDir = Directory(p.dirname(xfile.path));
        try {
          await Process.start('explorer', [exportDir.path]);
        } catch (_) {
          // best-effort; si falla igual dejamos el archivo exportado
        }
        if (context.mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('ASS exported to ${xfile.path}')),
            );
        }
      } else {
        await Share.shareXFiles(
          [xfile],
          text: 'ASS exportado',
          subject: 'ASS exportado',
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('Could not export: $e')));
      }
    }
  }

  Future<void> startSession(String projectId, String platform) async {
    final deviceId = SettingsService.instance.deviceId;
    final now = DateTime.now().millisecondsSinceEpoch;
    // Cierra sesiones previas abiertas para este dispositivo
    await (db.update(db.sessionLogs)
          ..where((t) => t.deviceId.equals(deviceId) & t.endedAtMs.isNull()))
        .write(SessionLogsCompanion(endedAtMs: Value(now)));

    await db
        .into(db.sessionLogs)
        .insert(
          SessionLogsCompanion.insert(
            sessionId: const Uuid().v4(),
            projectId: projectId,
            deviceId: deviceId,
            platform: platform,
            startedAtMs: now,
          ),
        );
  }

  Future<void> endSession(String projectId) async {
    final deviceId = SettingsService.instance.deviceId;
    final now = DateTime.now().millisecondsSinceEpoch;
    await (db.update(db.sessionLogs)..where(
          (t) =>
              t.projectId.equals(projectId) &
              t.deviceId.equals(deviceId) &
              t.endedAtMs.isNull(),
        ))
        .write(SessionLogsCompanion(endedAtMs: Value(now)));
  }

  Future<void> saveWindowsSession({
    required String sessionId,
    required String projectId,
    required int startedAtMs,
    required int endedAtMs,
  }) async {
    await db
        .into(db.sessionLogs)
        .insertOnConflictUpdate(
          SessionLogsCompanion.insert(
            sessionId: sessionId,
            projectId: projectId,
            deviceId: SettingsService.instance.deviceId,
            platform: 'windows',
            startedAtMs: startedAtMs,
            endedAtMs: Value(endedAtMs),
          ),
        );
  }

  Stream<SessionDurationSummary> watchSessionDurations(String projectId) {
    final q = (db.select(
      db.sessionLogs,
    )..where((t) => t.projectId.equals(projectId))).watch();
    return q.map((rows) => _computeSessionDurations(rows));
  }

  SessionDurationSummary _computeSessionDurations(List<SessionLog> sessions) {
    final now = DateTime.now().millisecondsSinceEpoch;
    final events = <_SessionEvent>[];
    for (final s in sessions) {
      // Older Windows sessions left open have no confirmed end time.
      if (s.platform == 'windows' && s.endedAtMs == null) continue;
      final end = s.endedAtMs ?? now;
      if (end <= s.startedAtMs) continue;
      events.add(
        _SessionEvent(time: s.startedAtMs, type: _Evt.start, session: s),
      );
      events.add(_SessionEvent(time: end, type: _Evt.end, session: s));
    }
    if (events.isEmpty) {
      return SessionDurationSummary(totalMs: 0, byPlatform: {});
    }
    events.sort((a, b) {
      final cmp = a.time.compareTo(b.time);
      if (cmp != 0) return cmp;
      // end before start when same time
      return a.type.index.compareTo(b.type.index);
    });

    final active = <SessionLog>[];
    SessionLog? primary;
    int lastTime = events.first.time;
    final totals = <String, int>{};

    for (final e in events) {
      final dt = e.time - lastTime;
      if (primary != null && dt > 0) {
        final plat = primary.platform;
        totals[plat] = (totals[plat] ?? 0) + dt;
      }

      if (e.type == _Evt.start) {
        active.add(e.session);
        active.sort((a, b) => a.startedAtMs.compareTo(b.startedAtMs));
      } else {
        active.removeWhere((s) => s.sessionId == e.session.sessionId);
      }

      primary = active.isEmpty ? null : active.first;
      lastTime = e.time;
    }

    final totalMs = totals.values.fold<int>(0, (a, b) => a + b);
    return SessionDurationSummary(totalMs: totalMs, byPlatform: totals);
  }

  Future<List<LineTiming>> fetchLineTimings(String projectId) async {
    final rows =
        await (db.select(db.subtitleLines)
              ..where((t) => t.projectId.equals(projectId))
              ..orderBy([(t) => OrderingTerm(expression: t.dialogueIndex)]))
            .get();
    return rows
        .map(
          (r) => LineTiming(
            lineId: r.lineId,
            dialogueIndex: r.dialogueIndex,
            startMs: r.startMs,
            endMs: r.endMs,
            selectedText: r.selectedText,
            sourceText: r.sourceText,
            originalText: r.originalText,
          ),
        )
        .toList();
  }

  Future<void> _touchProjectByLine(String lineId, int tsMs) async {
    final row = await (db.select(
      db.subtitleLines,
    )..where((t) => t.lineId.equals(lineId))).getSingleOrNull();
    if (row == null) return;
    await (db.update(db.projects)
          ..where((t) => t.projectId.equals(row.projectId)))
        .write(ProjectsCompanion(updatedAtMs: Value(tsMs)));
  }

  String? _normalizeActorName(String? actor) {
    final normalized = (actor ?? '')
        .replaceAll(RegExp(r'[\r\n,]+'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return normalized.isEmpty ? null : normalized;
  }

  String _replaceActorInDialoguePrefix(String dialoguePrefix, String actor) {
    final parts = <String>[];
    int commas = 0;
    int last = 0;

    for (int i = 0; i < dialoguePrefix.length; i++) {
      if (dialoguePrefix[i] == ',' && commas < 9) {
        parts.add(dialoguePrefix.substring(last, i));
        last = i + 1;
        commas++;
      }
    }
    parts.add(dialoguePrefix.substring(last));

    if (parts.length < 10) {
      return dialoguePrefix;
    }

    parts[4] = actor;
    return parts.join(',');
  }
}

enum _Evt { end, start }

class _SessionEvent {
  _SessionEvent({
    required this.time,
    required this.type,
    required this.session,
  });
  final int time;
  final _Evt type;
  final SessionLog session;
}
