import 'dart:io';

// Build-time environment switch: pass --dart-define=APP_ENV=staging to build
// against stage.signagexai.com. Defaults to production if not specified.
const String appEnvironment =
    String.fromEnvironment('APP_ENV', defaultValue: 'production');
const bool isStagingEnvironment = appEnvironment == 'staging';
const String apiHost =
    isStagingEnvironment ? 'stage.signagexai.com' : 'signagexai.com';

// mqttBroker/mqttPort used to be declared here too ('broker', 1883) but were
// never referenced anywhere -- dead, and a latent ambiguous-import trap:
// mqtt_client_service.dart declares its own real mqttBroker/mqttPort
// ('api.signagex.ai', 443, the actual broker the app connects to) as
// top-level consts in that file, so any file importing both unprefixed
// would get a genuine name collision the moment it tried to use either name.
/// Local testing only: `--dart-define=API_ORIGIN=http://localhost:3001`
/// points the player at a local backend, `FRONTEND_ORIGIN` at a local CMS.
/// Release builds never set them, so they keep the hosts above.
const String _apiOriginOverride = String.fromEnvironment('API_ORIGIN');
const String apiOrigin =
    _apiOriginOverride != '' ? _apiOriginOverride : 'https://$apiHost';
const String _frontendOriginOverride = String.fromEnvironment('FRONTEND_ORIGIN');

const String baseurl = "$apiOrigin/v1/";
/// Where the CMS web app runs. Kiosk campaigns open its /kiosk-play page
/// when a publish message carries no usable `player_url` of its own.
const String kioskFrontendBase = _frontendOriginOverride != ''
    ? _frontendOriginOverride
    : isStagingEnvironment
        ? "https://stage.signagexai.com"
        : "https://app.signagex.ai";
const String adCampaignProofOfPlayPath = "player/ad-campaign-proof-of-play";
const String port = "3002/";
bool isIos = Platform.isIOS;
bool isMac = Platform.isMacOS;
Map<String, dynamic> deviceInfoMap = {
  // The backend's message router dispatches on this field the same way our
  // own inbound MQTT handler dispatches on jsonObj["action"] -- the working
  // Android player sends "player_details" on every device-info payload.
  // Without it, the backend has no way to recognize this message as device
  // info at all, so App Version/Manufacturer/Resource Usage/etc. all stay
  // blank regardless of what's actually in the rest of the payload.
  "action": "player_details",
  if (!isIos || !isMac) ...{
    "mac_address": {
      "macAddress": [
        {"interface": "", "mac": ""},
        {"interface": "", "mac": ""}
      ],
      "platform": ""
    },
  },
  if (isIos || isMac) ...{"platform": "", "uuid": ""},
  "sender": "",
  "android_version": "",
  "webview_version": "",
  "player_version": "",
  // CI run number of the running binary ("v137"). player_version comes
  // from pubspec.yaml and never changes between builds, so this is the
  // only field that identifies which build a device is actually on.
  "build_id": "",
  "system_version": "",
  "last_seen": "",
  "device_model": "",
  "network_name": "",
  "time_zone": "",
  "last_ip_address": "",
  "latitude": 0.0,
  "longitude": 0.0,
  "cpu_information": {
    "cpu_architecture": "",
    "processor": "",
    "count_cores": 0
  },
  "memory_information": {
    "total_memory": 0,
    "available_memory": 0,
    "used_memory": 0
  },
  "battery_information": {
    "battery_percentage": 0,
    "formatted_voltage": 0,
    // Matches the working Android player's actual key spelling
    // (formatted_temperature) -- this was "formated_tempature" (typo'd,
    // missing letters), a key nothing in this app or the Android app ever
    // actually writes to.
    "formatted_temperature": 0.0
  },
  "cpu_usage": 0.0,
  "cpu_detailed_information": {
    "cpu_detailed_information": [
      {
        "processor": "",
        "BogoMIPS": "",
        "Features": "",
        "CPU_implementer": "",
        "CPU_architecture": "",
        "CPU_variant": "",
        "CPU_part": "",
        "CPU_revision": ""
      }
    ]
  },
  "hardware_details": {
    "brand": "",
    "device_id": "",
    "model": "",
    "id": "",
    "sdk": 0,
    "manufacturer": "",
    "user": "",
    "type": "",
    "base": 0,
    "incremental": "",
    "board": "",
    "host": "",
    "fingerprint": "",
    "version_code": "",
    "hard_drive": "",
    "ram": ""
  },
  "storage_info": {"total_storage": "", "available_storage": ""},
  "ram_info": "",
  "device_resolution": {"resolution": "", "density": 0},
  "camera_details": ""
};
