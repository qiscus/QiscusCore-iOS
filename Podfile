# Uncomment the next line to define a global platform for your project
platform :ios, '13.0'

target 'Example' do
  # Comment the next line if you're not using Swift and don't want to use dynamic frameworks
  use_frameworks!
  pod 'QiscusCore', :path => '.'
  # TESTING ONLY - switch to the released tag before release
  pod 'QiscusRealtime', :git => 'https://github.com/qiscus/QiscusRealtime-iOS.git', :branch => 'feature/phoenix-realtime-transport'
  #pod 'QiscusRealtime', '1.3.1'
  #pod 'QiscusRealtime', :path => '../QiscusRealtime'
end

target 'QiscusCore' do
    # Comment the next line if you're not using Swift and don't want to use dynamic frameworks
    use_frameworks!
    pod 'SwiftyJSON'
    # TESTING ONLY - switch to the released tag before release
    pod 'QiscusRealtime', :git => 'https://github.com/qiscus/QiscusRealtime-iOS.git', :branch => 'feature/phoenix-realtime-transport'
    #pod 'QiscusRealtime', '1.3.1'
    #pod 'QiscusRealtime', :path => '../QiscusRealtime'
end

target 'QiscusCoreTests' do
    # Comment the next line if you're not using Swift and don't want to use dynamic frameworks
    use_frameworks!
    pod 'Quick'
    pod 'Nimble'
end
