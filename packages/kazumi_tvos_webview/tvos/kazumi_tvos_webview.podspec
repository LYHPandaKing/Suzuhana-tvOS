Pod::Spec.new do |s|
  s.name             = 'kazumi_tvos_webview'
  s.version          = '0.1.0'
  s.summary          = 'tvOS WebKit video-source sniffer for Kazumi.'
  s.description      = <<-DESC
Loads the system WebKit at runtime (private on tvOS) and sniffs
m3u8/mp4 URLs from playback pages. Sideload-only.
                       DESC
  s.homepage         = 'https://github.com/Predidit/Kazumi'
  s.license          = { :type => 'GPL-3.0' }
  s.author           = { 'Kazumi' => 'kazumi@example.com' }
  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.platform         = :tvos, '15.0'
  s.frameworks       = 'AVFoundation', 'AVKit', 'UIKit'
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    # Do not depend on the Flutter pod: it does not declare tvOS.
    'FRAMEWORK_SEARCH_PATHS' => '"${PODS_ROOT}/../Flutter"',
  }
end
