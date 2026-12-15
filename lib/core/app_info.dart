/// App 版本号：日期 + 当日 build 序号，如 20261215build54。
/// 构建时通过 --dart-define=APP_VERSION=20261215build54 注入；
/// 未注入时使用默认值，保证 flutter run / 测试可用。
const String kAppVersion =
    String.fromEnvironment('APP_VERSION', defaultValue: '20261215build54');
