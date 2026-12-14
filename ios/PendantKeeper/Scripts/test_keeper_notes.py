"""Check the exact wiring of Keeper Notes without launching Shortcuts or sending text."""
import plistlib
import unittest
from keeper_notes import template


class KeeperNotesTests(unittest.TestCase):
    def test_only_nonempty_meeting_text_reaches_one_fresh_chat(self):
        workflow = plistlib.loads(plistlib.dumps(template(), fmt=plistlib.FMT_BINARY))
        self.assertEqual(workflow["WFWorkflowInputContentItemClasses"], [])
        actions = workflow["WFWorkflowActions"]
        keeper = "com.tinatsntx.pendantkeeper.sideload."
        self.assertEqual([a["WFWorkflowActionIdentifier"] for a in actions], [
            keeper + "NextKeeperMeetingIntent", "is.workflow.actions.conditional",
            "com.openai.chat.AskIntent", keeper + "SaveKeeperMeetingNotesIntent",
            "is.workflow.actions.conditional",
        ])
        get, check, ask, save, end = [a["WFWorkflowActionParameters"] for a in actions]
        self.assertEqual((check["WFControlFlowMode"], check["WFCondition"], end["WFControlFlowMode"]), (0, 100, 2))
        self.assertEqual(check["GroupingIdentifier"], end["GroupingIdentifier"])
        self.assertTrue(ask["newChat"])
        self.assertEqual(ask["AppIntentDescriptor"]["TeamIdentifier"], "2DC432GLL2")
        self.assertFalse(ask["continuous"])
        self.assertFalse(ask["ShowWhenRun"])
        self.assertEqual(ask["prompt"], check["WFInput"]["Variable"])
        self.assertEqual(ask["prompt"]["Value"]["OutputUUID"], get["UUID"])
        self.assertEqual(save["original"], ask["prompt"])
        self.assertEqual(save["notes"]["Value"]["OutputUUID"], ask["UUID"])
        self.assertNotEqual(get["UUID"], ask["UUID"])


if __name__ == "__main__":
    unittest.main()
