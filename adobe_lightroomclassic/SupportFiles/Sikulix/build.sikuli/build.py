script_path = os.path.dirname(os.path.abspath(sys.argv[0])) 
util_path = os.path.join(script_path, os.pardir, "util.sikuli")
sys.path.append(util_path)
import util
reload(util)
addImagePath(util_path) # This is needed to include screenshots from "util".

util.minimize_app("java")
setAutoWaitTimeout(20)
# Launch Admin Console, login and build the CreativeCloudDesktop installer
util.build_ccd()
util.build_adobe_app("select-app.png","lightroom classic","LightroomClassic_x64")

# Wait for the package download itself instead of the Admin Console folder button,
# which can take longer than a fixed image wait to appear for this app.
downloads_path = os.path.join(os.environ['USERPROFILE'], "Downloads")
adobefile_path = os.path.join(downloads_path, "LightroomClassic_x64_en_US_WIN_64.zip")
assert util.file_exists(adobefile_path, 600), "File not found after 10 minutes"
run('explorer "' + downloads_path + '"')
wait(15)
closeApp("Edge")
