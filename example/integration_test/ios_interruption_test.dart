// 兼容旧命令；新测试分别使用 contract / system 入口。
import 'support/ios_interruption_scenarios.dart';

void main() =>
    runIosInterruptionTests(real: const bool.fromEnvironment('M9_REAL'));
