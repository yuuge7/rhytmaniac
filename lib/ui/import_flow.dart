import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/medals.dart';
import '../core/util/ids.dart';
import '../data/pack_service.dart';
import '../platform/native_bridge.dart';
import '../state/providers.dart';
import 'widgets/common.dart';
import 'widgets/medals.dart';

/// The system file picker; says so when the phone has none.
Future<PickedFile?> pickFileOrTell(BuildContext context, List<String> mimeTypes) async {
  try {
    return await NativeBridge.instance.pickFile(mimeTypes);
  } on PlatformException catch (e) {
    if (context.mounted) showMessage(context, e.message ?? 'Could not open the file picker');
    return null;
  }
}

/// Runs [work] on a private copy of [file], which is deleted afterwards.
Future<T> withLocalCopy<T>(WidgetRef ref, PickedFile file, Future<T> Function(String path) work) async {
  final copy = File('${ref.read(servicesProvider).paths.tmpDir}/incoming_${newId()}.zip');
  try {
    await NativeBridge.instance.copyUri(file.uri, copy.path);
    return await work(copy.path);
  } finally {
    try {
      await copy.delete();
    } on FileSystemException {
      // Never written.
    }
  }
}

/// Imports a song or video; the progress card in the library shows how it goes.
Future<void> importSongFile(BuildContext context, WidgetRef ref, PickedFile file) async {
  try {
    await ref.read(importProvider.notifier).importPicked(file);
  } catch (e) {
    if (context.mounted) showMessage(context, 'Could not open the file: $e');
  }
}

/// Imports an osu! beatmap set (.osz) and says what came in.
Future<void> importOszFile(BuildContext context, WidgetRef ref, PickedFile file) async {
  try {
    final r = await ref.read(importProvider.notifier).importOsz(file);
    if (r == null || !context.mounted) return;
    final n = r.added.length;
    final skipped = r.skipped.isEmpty ? '' : ' Skipped ${r.skipped.length}: ${r.skipped.map((s) => '${s.version} (${s.reason})').join(', ')}.';
    showMessage(
      context,
      n > 0
          ? 'Added $n osu! difficult${n == 1 ? 'y' : 'ies'} to “${r.song.title}”.$skipped'
          : r.existingSong
              ? 'No playable difficulties in this set.$skipped'
              // The song itself is new: it came in with generated difficulties.
              : 'Added “${r.song.title}” with generated difficulties; none of the osu! ones can be played here.$skipped',
    );
    if (n == 0) return;
    final medals = await ref.read(progressProvider.notifier).bump(Counters.osuImports);
    if (context.mounted) announceMedals(context, medals);
  } catch (e) {
    if (context.mounted) showMessage(context, 'Could not open the file: $e');
  }
}

/// Imports a Rhytmaniac song pack. Returns false when the file isn't one.
Future<bool> importPackFile(BuildContext context, WidgetRef ref, PickedFile file, {bool quietIfNotPack = false}) async {
  final packs = ref.read(servicesProvider).packs;
  final library = ref.read(libraryProvider.notifier);
  try {
    final PackImportResult r;
    try {
      r = await withLocalCopy(ref, file, packs.importSongPack);
    } finally {
      // Songs that came in before a damaged one stay.
      await library.refresh();
    }
    if (context.mounted) {
      showMessage(context, r.songsAdded == 0 && r.mapsAdded == 0
          ? 'Nothing new in this pack'
          : 'Added ${r.songsAdded} song${r.songsAdded == 1 ? '' : 's'} and ${r.mapsAdded} difficult${r.mapsAdded == 1 ? 'y' : 'ies'}');
    }
    return true;
  } on NotAPackException catch (e) {
    if (!quietIfNotPack && context.mounted) showMessage(context, e.message);
    return false;
  } on FormatException catch (e) {
    // Ours, but not a song pack (a profile, or from a newer version).
    if (context.mounted) showMessage(context, e.message);
    return true;
  } catch (e) {
    if (context.mounted) showMessage(context, 'Could not import the pack: $e');
    return true;
  }
}

const _audioVideo = ['.mp3', '.m4a', '.aac', '.ogg', '.opus', '.wav', '.flac', '.mp4', '.mkv', '.webm', '.3gp', '.mov'];

/// A file opened with or shared to Rhytmaniac from another app: picks the
/// right importer by name and type.
Future<void> openIncomingFile(BuildContext context, WidgetRef ref, PickedFile file) async {
  final name = file.name.toLowerCase();
  final mime = (file.mime ?? '').toLowerCase();
  if (name.endsWith('.osz') || mime.contains('osu')) {
    await importOszFile(context, ref, file);
  } else if (name.endsWith('.zip') || mime == 'application/zip' || mime == 'application/x-zip-compressed') {
    // A pack, or an .osz someone renamed.
    final wasPack = await importPackFile(context, ref, file, quietIfNotPack: true);
    if (!wasPack && context.mounted) await importOszFile(context, ref, file);
  } else if (mime.startsWith('audio/') || mime.startsWith('video/') || _audioVideo.any(name.endsWith)) {
    await importSongFile(context, ref, file);
  } else if (context.mounted) {
    showMessage(context, 'Rhytmaniac can’t open “${file.name}”. Try a song, a video, an .osz or a song pack.');
  }
}
