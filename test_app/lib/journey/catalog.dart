import 'journey_core.dart';
import 'steps_a_launch.dart';
import 'steps_b_sidebar.dart';
import 'steps_c_browse.dart';
import 'steps_d_search.dart';
import 'steps_e_detail.dart';
import 'steps_f_play.dart';
import 'steps_g_player.dart';
import 'steps_h_errors.dart';
import 'steps_i_settings.dart';
import 'steps_j_polish.dart';
import 'steps_k_device.dart';
import 'steps_m_perf.dart';
import 'steps_n_routes.dart';
import 'steps_p_engine.dart';
import 'steps_p_formats.dart';
import 'steps_u_clumsy.dart';
import 'steps_z_debug.dart';

/// The whole journey as data, in order. [sections] is a string of section
/// letters, for example "ABCDE" (or "all" for every stage).
StepList stepsFor(String sections) {
  final s = sections == 'all' ? allSections : sections;
  return [
    if (s.contains('A')) ...stepsA(),
    if (s.contains('B')) ...stepsB(),
    if (s.contains('C')) ...stepsC(),
    if (s.contains('D')) ...stepsD(),
    if (s.contains('E')) ...stepsE(),
    if (s.contains('F')) ...stepsF(),
    if (s.contains('Y'))
      ...stepsF().where((s) => s.id == 'F6'), // torrent step alone
    if (s.contains('G')) ...stepsG(),
    if (s.contains('T')) ...stepsT(),
    if (s.contains('U')) ...stepsU(),
    if (s.contains('H')) ...stepsH(),
    if (s.contains('I')) ...stepsI(),
    if (s.contains('P')) ...[
      ...stepsP(),
      ...stepsPFormats(),
    ],
    if (s.contains('M')) ...stepsM(),
    if (s.contains('N')) ...stepsN(),
    if (s.contains('J')) ...stepsJ(),
    if (s.contains('K')) ...stepsK(),
    if (s.contains('Z')) ...stepsZ(),
  ];
}

/// The stages the Test page shows, in run order: section letter and name.
const stages = <(String, String)>[
  ('A', 'Launch and load time'),
  ('B', 'Sidebar and navigation'),
  ('C', 'Browse and scrolling'),
  ('D', 'Search'),
  ('E', 'Title pages'),
  ('F', 'Sources and first frame'),
  ('G', 'Player controls'),
  ('U', 'Clumsy user'),
  ('H', 'Errors and recovery'),
  ('I', 'Settings'),
  ('P', 'Playback engine'),
  ('K', 'TV and phone gestures'),
  ('M', 'Speed baseline (perf lines)'),
  ('N', 'Network routes'),
  ('J', 'Layout and relaunch'),
];

String get allSections => stages.map((s) => s.$1).join();

/// Steps whose time is a headline number on the Test page.
const headlineTimings = <String, String>{
  'A1': 'App launch to Home',
  'D1': 'Search results',
  'E1': 'Open a title',
  'C5': 'Open three genres',
  'F1': 'Sources list opens',
  'F6': 'First video frame (torrent)',
  'F6d': 'First video frame (torrent, 5 GB disk)',
  'U4': 'Slowest of five title opens',
};
