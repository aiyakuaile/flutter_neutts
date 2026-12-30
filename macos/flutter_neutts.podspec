#
# flutter_neutts macOS: downloads the prebuilt NeuTTS.xcframework (with the
# neutts-data folder inside it) from this repo's GitHub Release at pod
# install time and verifies SHA256. Fails loudly on download/verify errors.
#
Pod::Spec.new do |s|
  s.name             = 'flutter_neutts'
  s.version          = '0.1.0'
  s.summary          = 'On-device NeuTTS Mini 1 text-to-speech (FFI).'
  s.description      = 'Prebuilt NeuTTS native library for Flutter via FFI.'
  s.homepage         = 'https://github.com/aiyakuaile/flutter_neutts'
  s.license          = { :type => 'MIT', :file => '../LICENSE' }
  s.author           = { 'aiyakuaile' => 'aiyakuaile@users.noreply.github.com' }
  s.source           = { :path => '.' }
  s.platform         = :osx, '13.0'
  s.prepare_command  = <<-CMD
    sh ../tool/fetch_prebuilt.sh macos Frameworks
  CMD
  s.vendored_frameworks = 'Frameworks/NeuTTS.xcframework'
  s.dependency 'FlutterMacOS'
  s.pod_target_xcconfig = { 'DEFINES_MODULE' => 'YES' }
end
