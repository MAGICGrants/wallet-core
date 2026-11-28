#
# To learn more about a Podspec see http://guides.cocoapods.org/syntax/podspec.html.
# Run `pod lib lint wallet_monero_oxide.podspec` to validate before publishing.
#
Pod::Spec.new do |s|
  s.name             = 'wallet_monero_oxide'
  s.version          = '0.0.1'
  s.summary          = 'Monero wallet backend in Rust on monero-oxide.'
  s.description      = <<-DESC
Monero wallet backend in Rust on monero-oxide.
                       DESC
  s.homepage         = 'https://github.com/MAGICGrants/wallet-core'
  s.license          = { :type => 'MIT' }
  s.author           = { 'MAGIC Grants' => 'info@magicgrants.org' }

  s.source           = { :path => '.' }
  s.source_files     = 'Classes/**/*'
  s.dependency 'Flutter'
  s.platform = :ios, '15.0'

  s.script_phase = {
    :name => 'Build Rust library',
    # First argument is relative path to the `rust` folder, second is name of rust library
    :script => 'sh "$PODS_TARGET_SRCROOT/../cargokit/build_pod.sh" ../rust monero_oxide_ffi',
    :execution_position => :before_compile,
    :input_files => ['${BUILT_PRODUCTS_DIR}/cargokit_phony'],
    # Let XCode know that the static library referenced in -force_load below is
    # created by this build step.
    :output_files => ["${BUILT_PRODUCTS_DIR}/libmonero_oxide_ffi.a"],
  }
  s.pod_target_xcconfig = {
    'DEFINES_MODULE' => 'YES',
    # Flutter.framework does not contain a i386 slice.
    'EXCLUDED_ARCHS[sdk=iphonesimulator*]' => 'i386',
    'EXCLUDED_ARCHS' => 'armv7',
    'OTHER_LDFLAGS' => '-force_load ${BUILT_PRODUCTS_DIR}/libmonero_oxide_ffi.a',
  }
  s.user_target_xcconfig = {
     'EXCLUDED_ARCHS' => 'armv7',
  }
end
