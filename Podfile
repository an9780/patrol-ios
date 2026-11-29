source 'https://cdn.cocoapods.org/'
platform :ios, '15.0'

target 'PatrolCheckin' do
  pod 'MobileVLCKit', '3.7.5'

  target 'PatrolCheckinTests' do
    inherit! :search_paths
  end
end

post_install do |installer|
  installer.pods_project.targets.each do |target|
    next unless target.name == 'MobileVLCKit'

    target.build_configurations.each do |configuration|
      configuration.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '15.0'
    end
  end
end
