// 兼容旧系统竞争入口。
import 'support/android_interruption_scenarios.dart';

void main() => runAndroidInterruptionTests(injected: false);
