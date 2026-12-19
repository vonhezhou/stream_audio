import 'package:flutter_test/flutter_test.dart';

import '../tool/android_memory.dart';

void main() {
  test('rollup keeps private and shared counts separate in bytes', () {
    expect(
      parseMemoryRollup('''
00000000-ffffffff ---p 00000000 00:00 0 [rollup]
Pss:                50 kB
Private_Dirty:      20 kB
Shared_Clean:       60 kB
Pss_Anon:            0 kB
Pss_File:          100 B
SwapPss:             ? kB
'''),
      {
        'Pss': 51200,
        'Private_Dirty': 20480,
        'Shared_Clean': 61440,
        'Pss_Anon': 0,
      },
    );
  });
}
