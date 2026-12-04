# Tamix IPTV · iPhone: turns the project `npx cap add ios` generates into
# Tamix's. Runs on the macOS build machine (GitHub Actions), from the folder
# that holds `capacitor.config.json`, `ios/` and `native/` (this file's
# folder). It copies the native Swift files (and the one Objective-C bridge to
# libvlc, with its bridging header) into the app and adds them to its target,
# points the storyboard at MainViewController (which registers the plugins),
# lets the app reach providers over http, keeps it landscape and full screen,
# puts Tamix's icon and adds VLC.
require 'fileutils'
require 'json'
require 'xcodeproj'

native = __dir__
root = Dir.pwd
app_dir = File.join(root, 'ios/App/App')
project_path = File.join(root, 'ios/App/App.xcodeproj')

project = Xcodeproj::Project.open(project_path)
target = project.targets.find { |t| t.name == 'App' } or abort('No App target')
group = project.main_group['App'] or abort('No App group')
Dir[File.join(native, '*.swift')].sort.each do |source|
  name = File.basename(source)
  FileUtils.cp(source, File.join(app_dir, name))
  next if group.files.any? { |file| file.path == name }
  target.source_build_phase.add_file_reference(group.new_reference(name))
  puts "added #{name}"
end
# The one Objective-C file (TamixPipBridge): the only place that touches
# libvlc's C API, for Picture in Picture. Swift sees it through the bridging
# header; the headers are added to the project but not compiled.
Dir[File.join(native, '*.m')].sort.each do |source|
  name = File.basename(source)
  FileUtils.cp(source, File.join(app_dir, name))
  next if group.files.any? { |file| file.path == name }
  target.source_build_phase.add_file_reference(group.new_reference(name))
  puts "added #{name}"
end
Dir[File.join(native, '*.h')].sort.each do |header|
  name = File.basename(header)
  FileUtils.cp(header, File.join(app_dir, name))
  next if group.files.any? { |file| file.path == name }
  group.new_reference(name)
  puts "added #{name}"
end
target.build_configurations.each do |config|
  config.build_settings['SWIFT_OBJC_BRIDGING_HEADER'] = 'App/TamixApp-Bridging-Header.h'
end
project.save

storyboard = File.join(app_dir, 'Base.lproj/Main.storyboard')
text = File.read(storyboard)
replaced = text.sub(
  /customClass="CAPBridgeViewController" customModule="Capacitor"/,
  'customClass="MainViewController" customModule="App" customModuleProvider="target"'
)
abort('Storyboard: CAPBridgeViewController not found') if replaced == text && !text.include?('MainViewController')
File.write(storyboard, replaced)

plist = File.join(app_dir, 'Info.plist')
buddy = lambda { |command| system('/usr/libexec/PlistBuddy', '-c', command, plist) }
buddy.call('Delete :NSAppTransportSecurity')
buddy.call('Add :NSAppTransportSecurity dict')
# This key ALONE lifts the https requirement everywhere (URLSession, web view,
# media). iOS ignores it when any of the narrower keys is present as well
# (InWebContent, ForMedia, LocalNetworking): with them, every http request of
# URLSession failed with -1022 and no http-only provider could connect.
buddy.call('Add :NSAppTransportSecurity:NSAllowsArbitraryLoads bool true') or abort('Info.plist: NSAllowsArbitraryLoads')
buddy.call('Set :CFBundleDisplayName Tamix IPTV') || buddy.call('Add :CFBundleDisplayName string Tamix IPTV')
# Picture in Picture needs the app to be allowed to play audio in the
# background (iOS keeps the window over other apps only then).
buddy.call('Delete :UIBackgroundModes')
buddy.call('Add :UIBackgroundModes array') or abort('Info.plist: UIBackgroundModes')
buddy.call('Add :UIBackgroundModes:0 string audio') or abort('Info.plist: UIBackgroundModes')
# Files the user downloads show in the Files app.
buddy.call('Add :UIFileSharingEnabled bool true')
buddy.call('Add :LSSupportsOpeningDocumentsInPlace bool true')

# Always landscape and full screen, on iPhone and iPad.
landscape = %w[UIInterfaceOrientationLandscapeLeft UIInterfaceOrientationLandscapeRight]
%w[UISupportedInterfaceOrientations UISupportedInterfaceOrientations~ipad].each do |key|
  buddy.call("Delete :#{key}")
  buddy.call("Add :#{key} array") or abort("Info.plist: #{key}")
  landscape.each_with_index { |value, index| buddy.call("Add :#{key}:#{index} string #{value}") or abort("Info.plist: #{key}") }
end
set_flag = lambda do |key|
  buddy.call("Set :#{key} true") || buddy.call("Add :#{key} bool true") || abort("Info.plist: #{key}")
end
# iPad only honours the orientations of an app that opts out of multitasking.
set_flag.call('UIRequiresFullScreen')
set_flag.call('UIStatusBarHidden')
set_flag.call('UIViewControllerBasedStatusBarAppearance')

# The page draws edge to edge (viewport-fit=cover) and keeps its own safe
# areas; a native inset on top of them would leave them twice. `cap sync`,
# which runs after this script, copies the file into the app.
config_path = File.join(root, 'capacitor.config.json')
if File.exist?(config_path)
  config = JSON.parse(File.read(config_path))
  config['ios'] = (config['ios'] || {}).merge('contentInset' => 'never')
  File.write(config_path, "#{JSON.pretty_generate(config)}\n")
end

# The app icon: Tamix's, not the Capacitor logo the template ships with
# (Alejandro, 27-nov-2026: «no tiene icono»). One 1024 px opaque PNG; Xcode
# makes every size from it.
icon_set = File.join(app_dir, 'Assets.xcassets/AppIcon.appiconset')
abort('No AppIcon.appiconset') unless Dir.exist?(icon_set)
Dir[File.join(icon_set, '*.png')].each { |old| File.delete(old) }
FileUtils.cp(File.join(native, 'AppIcon-1024.png'), File.join(icon_set, 'AppIcon-1024.png'))
File.write(File.join(icon_set, 'Contents.json'), <<~JSON)
  {
    "images" : [
      { "filename" : "AppIcon-1024.png", "idiom" : "universal", "platform" : "ios", "size" : "1024x1024" }
    ],
    "info" : { "author" : "xcode", "version" : 1 }
  }
JSON
puts 'app icon: Tamix'

podfile = File.join(root, 'ios/App/Podfile')
pods = File.read(podfile)
unless pods.include?('MobileVLCKit')
  pods = pods.sub(/^(\s*)capacitor_pods\s*$/) { "#{$1}capacitor_pods\n#{$1}pod 'MobileVLCKit', '~> 3.6.0'" }
  abort('Podfile: capacitor_pods not found') unless pods.include?('MobileVLCKit')
  File.write(podfile, pods)
end
puts 'Tamix iOS project ready'
