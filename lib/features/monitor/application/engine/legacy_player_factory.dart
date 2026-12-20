import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

class LegacyPlayerFactory {
  const LegacyPlayerFactory();

  Player createPlayer(PlayerConfiguration configuration) {
    MediaKit.ensureInitialized();
    return Player(configuration: configuration);
  }

  VideoController createController(
    Player player,
    VideoControllerConfiguration configuration,
  ) => VideoController(player, configuration: configuration);
}
