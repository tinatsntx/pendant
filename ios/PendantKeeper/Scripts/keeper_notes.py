#!/usr/bin/env python3
"""Build the empty Keeper Notes template. It contains no account data or meeting text."""
import pathlib
import plistlib
import sys
import uuid

KEEPER = "com.tinatsntx.pendantkeeper.sideload"
CHATGPT = "com.openai.chat"
IF = "is.workflow.actions.conditional"


def identifier(key):
    return str(uuid.uuid5(uuid.NAMESPACE_URL, KEEPER + "." + key)).upper()


def output(action, name):
    return {
        "WFSerializationType": "WFTextTokenAttachment",
        "Value": {"Type": "ActionOutput", "OutputUUID": identifier(action), "OutputName": name},
    }


def action(key, bundle, intent, **parameters):
    app = "ChatGPT" if bundle == CHATGPT else "Pendant Keeper"
    # Keeper is re-signed by its owner. There is no single team ID for all installs.
    descriptor = {"AppIntentIdentifier": intent, "BundleIdentifier": bundle, "Name": app}
    if bundle == CHATGPT:
        # Exact public app pair from chatgpt.com/.well-known/apple-app-site-association.
        descriptor["TeamIdentifier"] = "2DC432GLL2"
    return {
        "WFWorkflowActionIdentifier": bundle + "." + intent,
        "WFWorkflowActionParameters": {
            "AppIntentDescriptor": descriptor, "UUID": identifier(key), "ShowWhenRun": False, **parameters,
        },
    }


def condition(mode, **parameters):
    return {
        "WFWorkflowActionIdentifier": IF,
        "WFWorkflowActionParameters": {
            "WFControlFlowMode": mode, "GroupingIdentifier": identifier("if"), **parameters,
        },
    }


def template():
    meeting = output("meeting", "Next Keeper Meeting")
    reply = output("draft", "Response")
    return {
        "WFWorkflowName": "Keeper Notes",
        "WFWorkflowClientVersion": "4000",
        "WFWorkflowMinimumClientVersion": 900,
        "WFWorkflowMinimumClientVersionString": "900",
        "WFWorkflowIcon": {"WFWorkflowIconGlyphNumber": 61440, "WFWorkflowIconStartColor": 4282601983},
        "WFWorkflowTypes": [],
        "WFWorkflowInputContentItemClasses": [],
        "WFWorkflowOutputContentItemClasses": [],
        "WFWorkflowActions": [
            action("meeting", KEEPER, "NextKeeperMeetingIntent"),
            condition(0, WFCondition=100, WFInput={"Type": "Variable", "Variable": meeting}),
            action("draft", CHATGPT, "AskIntent", newChat=True, continuous=False, prompt=meeting),
            action("save", KEEPER, "SaveKeeperMeetingNotesIntent", original=meeting, notes=reply),
            condition(2, UUID=identifier("end")),
        ],
    }


if __name__ == "__main__":
    pathlib.Path(sys.argv[1]).write_bytes(plistlib.dumps(template(), fmt=plistlib.FMT_BINARY))
