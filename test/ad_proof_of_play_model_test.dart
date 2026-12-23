import 'package:flutter_test/flutter_test.dart';

import 'package:digital_signage/models/ad_proof_of_play_model.dart';
import 'package:digital_signage/models/compaign_model.dart';

AdProofOfPlayRequest _sample({String status = 'completed'}) {
  return AdProofOfPlayRequest(
    playerCode: 'PLAYER-1',
    adCampaignId: 'camp-1',
    campaignId: 'campaign-1',
    adCampaignItemId: 'item-1',
    contentId: 'content-1',
    slotTimelineId: 'slot-123',
    adZoneId: 'zone-1',
    zoneId: 2,
    zoneName: 'Zone 2',
    creativeName: 'Creative A',
    creativeUrl: 'https://example.invalid/ad.mp4',
    mediaType: 'video/mp4',
    status: status,
    durationSeconds: 15,
    completionPercent: 100,
    playedAt: formatProofOfPlayPlayedAt(DateTime.utc(2026, 5, 22, 20, 27, 5)),
    errorMessage: null,
  );
}

void main() {
  group('AdProofOfPlayRequest — W17 retry-queue persistence', () {
    test('round-trips through toJson/fromJson unchanged', () {
      final original = _sample();
      final restored = AdProofOfPlayRequest.fromJson(original.toJson());
      expect(restored.toJson(), original.toJson());
    });

    test('round-trips an error message correctly, including null', () {
      final withError = AdProofOfPlayRequest(
        playerCode: 'P',
        adCampaignId: 'a',
        campaignId: 'c',
        adCampaignItemId: 'i',
        contentId: 'k',
        slotTimelineId: 's',
        adZoneId: 'z',
        zoneId: 1,
        zoneName: 'Z',
        creativeName: 'N',
        creativeUrl: 'u',
        mediaType: 'video/mp4',
        status: 'failed',
        durationSeconds: 10,
        completionPercent: 0,
        playedAt: formatProofOfPlayPlayedAt(),
        errorMessage: 'creative_load_error',
      );
      final restored = AdProofOfPlayRequest.fromJson(withError.toJson());
      expect(restored.errorMessage, 'creative_load_error');

      final withoutError = _sample();
      final restoredNoError =
          AdProofOfPlayRequest.fromJson(withoutError.toJson());
      expect(restoredNoError.errorMessage, isNull);
    });

    test('dedupKey is the play\'s own id: repeated plays of one slot are all kept', () {
      final first = _sample(status: 'completed');
      final second = _sample(status: 'completed');
      // Two showings of the same slot (an ad alone in its zone, plays while
      // offline) are two plays, not one.
      expect(first.dedupKey, isNot(second.dedupKey));
      // The same play read back from the retry queue is the same play.
      expect(AdProofOfPlayRequest.fromJson(first.toJson()).dedupKey, first.dedupKey);
    });

    test('a partial ad play sends the seconds it was shown; a full one its slot length', () {
      final ad = MediaItem(
        id: 'zone1_adslot2',
        mediaType: 'ad_slot',
        settings: Settings(duration: 15, adCampaignId: 'camp-1'),
      );
      final played = DateTime.utc(2026, 12, 24, 10, 0, 0);
      final full = ad.toProofOfPlayRequest(
          playerCode: 'P', campaignId: 'c', zoneId: 1, status: 'completed', playedAt: played);
      expect(full.durationSeconds, 15);
      expect(full.completionPercent, 100);
      expect(full.playedAt, '2026-12-24T10:00:00.000Z');
      final cut = ad.toProofOfPlayRequest(
          playerCode: 'P', campaignId: 'c', zoneId: 1, status: 'partial',
          completionPercent: 33, shownSeconds: 5, playedAt: played);
      expect(cut.durationSeconds, 5);
      expect(cut.completionPercent, 33);
    });
  });
}
