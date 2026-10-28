import 'support/ios_interruption_scenarios.dart';

void main() => runIosInterruptionTests(
  real: true,
  autoRecover: const bool.fromEnvironment(
    'M9_AUTO_RECOVER',
    defaultValue: true,
  ),
);
