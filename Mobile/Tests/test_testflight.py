import unittest
from unittest.mock import Mock, patch

import testflight_api as tf


class DistributionTests(unittest.TestCase):
    def setUp(self):
        self.api = Mock()
        self.build = {
            "id": "four",
            "attributes": {
                "version": "4",
                "expired": False,
                "processingState": "VALID",
                "buildAudienceType": "APP_STORE_ELIGIBLE",
            },
        }
        self.detail = {
            "data": {
                "attributes": {
                    "internalBuildState": "IN_BETA_TESTING",
                    "externalBuildState": "READY_FOR_BETA_SUBMISSION",
                }
            }
        }

    def test_assignment_and_verification(self):
        self.api.rows.side_effect = [iter([]), iter([self.build]), [], iter([self.build]), [{"id": "four"}]]
        self.api.call.side_effect = [
            {"data": {"attributes": {"internalBuildState": "READY_FOR_BETA_TESTING"}}}, {}, self.detail]
        with patch.object(tf.time, "sleep"):
            tf.distribute(self.api, "1.0.0", 4)
        writes = [c for c in self.api.call.call_args_list if c.kwargs.get("body")]
        self.assertEqual(len(writes), 1)
        self.assertEqual(writes[0].args, (f"betaGroups/{tf.GROUP}/relationships/builds",))
        self.assertEqual(writes[0].kwargs["body"]["data"], [{"type": "builds", "id": "four"}])

    def test_already_assigned(self):
        self.api.rows.side_effect = [iter([self.build]), [{"id": "four"}]]
        self.api.call.return_value = self.detail
        tf.distribute(self.api, "1.0.0", 4)
        self.api.call.assert_called_once_with("builds/four/buildBetaDetail")

    def test_read_only_does_not_assign(self):
        self.api.rows.side_effect = [iter([self.build]), []]
        self.api.call.return_value = self.detail
        with self.assertRaises(RuntimeError):
            tf.distribute(self.api, "1.0.0", 4, read_only=True)
        self.api.call.assert_called_once_with("builds/four/buildBetaDetail")

    def test_external_group_preflight_requires_internal_eli(self):
        self.api.call.return_value = {"data": {"attributes": {"bundleId": tf.BUNDLE}}}
        self.api.rows.return_value = [{"id": tf.GROUP, "attributes": {"name": "Eli", "isInternalGroup": False}}]
        with self.assertRaises(RuntimeError):
            tf.preflight(self.api)

    def test_preflight_with_external_group(self):
        self.api.call.return_value = {"data": {"attributes": {"bundleId": tf.BUNDLE}}}
        self.api.rows.return_value = [
            {"id": tf.GROUP, "attributes": {"name": "Eli", "isInternalGroup": True}},
            {"id": tf.EXTERNAL_GROUP, "attributes": {"name": tf.EXTERNAL_GROUP_NAME, "isInternalGroup": False}},
        ]
        tf.preflight(self.api, include_external=True)

    def test_external_assignment_and_whats_new(self):
        self.api.rows.side_effect = [
            iter([self.build]),
            [{"id": "four"}],
            [],
            [{"id": "loc-1", "attributes": {"locale": "en-US", "whatsNew": None}}],
            iter([self.build]),
            [{"id": "four"}],
            [{"id": "four"}],
        ]
        self.api.call.side_effect = [self.detail, {}, {}, self.detail]
        with patch.object(tf.time, "sleep"):
            tf.distribute(self.api, "1.0.0", 4, include_external=True, whats_new="Test build notes")
        writes = [c for c in self.api.call.call_args_list if c.kwargs.get("body")]
        self.assertEqual(len(writes), 2)
        self.assertEqual(writes[0].args, ("betaBuildLocalizations/loc-1",))
        self.assertEqual(writes[0].kwargs["method"], "PATCH")
        self.assertEqual(writes[0].kwargs["body"]["data"]["attributes"]["whatsNew"], "Test build notes")
        self.assertEqual(writes[1].args, (f"betaGroups/{tf.EXTERNAL_GROUP}/relationships/builds",))
        self.assertEqual(writes[1].kwargs["body"]["data"], [{"type": "builds", "id": "four"}])

    def test_external_rejects_internal_only_build(self):
        self.build["attributes"]["buildAudienceType"] = "INTERNAL_ONLY"
        self.detail["data"]["attributes"]["externalBuildState"] = "NOT_APPLICABLE"
        self.api.rows.side_effect = [iter([self.build]), [{"id": "four"}]]
        self.api.call.return_value = self.detail
        with self.assertRaises(RuntimeError):
            tf.distribute(self.api, "1.0.0", 4, include_external=True)

    def test_invalid_build(self):
        self.build["attributes"]["processingState"] = "INVALID"
        self.api.rows.return_value = iter([self.build])
        with self.assertRaises(RuntimeError):
            tf.distribute(self.api, "1.0.0", 4)
        self.api.call.assert_not_called()
