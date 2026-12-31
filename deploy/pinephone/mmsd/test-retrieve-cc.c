#include <glib.h>
#include "mmsutil.h"

int
main (void)
{
  struct mms_message msg = {0};
  const unsigned char pdu[] =
    "\x8c\x84\x8d\x93\x85\x01\x01"
    "\x97" "+12025550100/TYPE=PLMN\0"
    "\x82" "+12025550102/TYPE=PLMN\0";
  g_assert_true (mms_message_decode (pdu, sizeof (pdu) - 1, &msg));
  g_assert_cmpstr (msg.rc.to, ==, "+12025550100/TYPE=PLMN,+12025550102/TYPE=PLMN");
  g_free (msg.rc.to);
  g_free (msg.transaction_id);
  return 0;
}
