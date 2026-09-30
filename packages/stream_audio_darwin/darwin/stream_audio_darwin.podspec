#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint stream_audio_darwin.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'stream_audio_darwin'
  s.version          = '0.0.1'
  s.summary          = 'Shared iOS/macOS registration scaffold for stream_audio.'
  s.description      = <<-DESC
Shared iOS/macOS registration scaffold for stream_audio.
                       DESC
  # Local development only. Set homepage, author and license before publication.
  s.source           = { :path => '.' }
  s.source_files = 'stream_audio_darwin/Sources/stream_audio_darwin/**/*', 'stream_audio_darwin/Sources/StreamAudioOpus/**/*.{c,h}'
  s.public_header_files = 'stream_audio_darwin/Sources/StreamAudioOpus/include/*.h'
  opus_root = '$(PODS_TARGET_SRCROOT)/stream_audio_darwin/Sources/StreamAudioOpus'
  s.pod_target_xcconfig = {
    'HEADER_SEARCH_PATHS' => "#{opus_root}/include #{opus_root}/vendor #{opus_root}/vendor/include #{opus_root}/vendor/celt #{opus_root}/vendor/silk #{opus_root}/vendor/silk/float #{opus_root}/vendor/dnn #{opus_root}/ogg_vendor/libogg-1.3.6/include #{opus_root}/ogg_vendor/opusfile-0.12/include",
    'GCC_PREPROCESSOR_DEFINITIONS' => '$(inherited) OPUS_BUILD VAR_ARRAYS DISABLE_DEBUG_FLOAT ENABLE_HARDENING'
  }

  # Set the deployment targets for both iOS and macOS.
  s.ios.deployment_target = '15.0'
  s.osx.deployment_target = '12.0'

  # Define the platform-specific dependencies.
  s.ios.dependency 'Flutter'
  s.osx.dependency 'FlutterMacOS'

  # Flutter.framework does not contain a i386 slice, which is specific to iOS.
  s.ios.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386' }
  s.osx.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }

  s.swift_version = '5.0'

  # If your plugin requires a privacy manifest, for example if it uses any
  # required reason APIs, update the PrivacyInfo.xcprivacy file to describe your
  # plugin's privacy impact, and then uncomment this line. For more information,
  # see https://developer.apple.com/documentation/bundleresources/privacy_manifest_files
  # s.resource_bundles = {'stream_audio_darwin_privacy' => ['stream_audio_darwin/Sources/stream_audio_darwin/PrivacyInfo.xcprivacy']}
end
