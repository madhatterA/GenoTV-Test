Pod::Spec.new do |s|
  s.name             = 'platform_services'
  s.version          = '0.0.1'
  s.summary          = 'Cross-platform display, audio, HDR, and lifecycle services.'
  s.description      = 'Native capability and lifecycle services for the video player.'
  s.homepage         = 'https://genotv.example.invalid'
  s.author           = { 'video player' => 'noreply@example.invalid' }
  s.license          = { :type => 'MIT' }
  s.source           = { :path => '.' }
  s.source_files = 'platform_services/Sources/**/*.{swift,c,h}'
  # No Flutter CocoaPod on tvOS (it does not declare tvOS); Flutter.framework comes from the host Podfile's search path.
  s.xcconfig = { 'FRAMEWORK_SEARCH_PATHS' => '"${PODS_ROOT}/../Flutter"' }
  s.platform = :tvos, '15.0'

  # Flutter.framework does not contain a i386 slice.
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES', 'EXCLUDED_ARCHS[sdk=appletvsimulator*]' => 'i386' }
  s.frameworks = 'AVKit'
  s.swift_version = '5.0'

  s.resource_bundles = {'platform_services_privacy' => ['platform_services/Sources/platform_services/PrivacyInfo.xcprivacy']}
end
