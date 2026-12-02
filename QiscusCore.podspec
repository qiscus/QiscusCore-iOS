Pod::Spec.new do |s|
s.name         = "QiscusCore"
s.version      = "1.14.17"
s.summary      = "Qiscus Core SDK for iOS"
s.description  = <<-DESC
Qiscus SDK for iOS contains Qiscus public Model.
DESC
s.homepage     = "https://qiscus.com"
s.license      = "MIT"
s.author       = "Qiscus"
s.source       = { :git => "https://github.com/qiscus/QiscusCore-iOS.git", :tag => "#{s.version}" }
s.source_files  = "QiscusCore", "Source/QiscusCore/**/*.{h,m,swift,xib}"
#s.resources 	= "Source/QiscusCore/**/*.xcassets"
s.resource_bundles = {
    'QiscusCore' => ['Source/QiscusCore/**/*.{lproj,xib,xcassets,imageset,png,xcdatamodeld,xcdatamodel}']
}
s.platform      = :ios, "13.0"
s.ios.frameworks = ["UIKit", "QuartzCore", "CFNetwork", "Security", "Foundation", "MobileCoreServices", "CoreData"]
# TESTING ONLY - switch to the released tag before release.
# A podspec cannot reference a git branch: for testing, point the app Podfile at
#   pod 'QiscusRealtime', :git => 'https://github.com/qiscus/QiscusRealtime-iOS.git', :branch => 'feature/phoenix-realtime-transport'
# (the dependency below stays on the released version, a Podfile :git entry overrides it).
s.dependency 'QiscusRealtime', '1.9.0'
s.dependency 'SwiftyJSON'
end
