#include "emacsos-policy.h"

static void
test_origin (void)
{
  const char *origin = "http://carrier.example:8080";
  const char *blocked[] = {
    "http://carrier.example.evil:8080/mms",
    "http://carrier.example:80/mms",
    "https://carrier.example:8080/mms",
    "http://user@carrier.example:8080/mms",
    "http://carrier.example:8080/mms#fragment",
    "file:///etc/passwd", "http://127.0.0.1:8080/mms", NULL
  };
  int i;
  g_assert_true (mms_allowed_location (origin, "http://carrier.example:8080/mms?token=synthetic"));
  g_assert_true (mms_allowed_location ("http://carrier.example", "http://CARRIER.example:80/mms"));
  g_assert_false (mms_allowed_location (NULL, "http://carrier.example:8080/mms"));
  g_assert_false (mms_allowed_location ("http://carrier.example/path", "http://carrier.example/mms"));
  for (i = 0; blocked[i]; i++)
    g_assert_false (mms_allowed_location (origin, blocked[i]));
}

static void
test_response_limit (void)
{
  g_autoptr(GByteArray) body = g_byte_array_new ();
  g_autofree guint8 *data = g_malloc0 (MMS_RESPONSE_LIMIT);
  g_autoptr(GBytes) full = g_bytes_new_static (data, MMS_RESPONSE_LIMIT);
  g_autoptr(GBytes) one = g_bytes_new_static ("x", 1);
  g_assert_true (mms_append_response (body, full));
  g_assert_false (mms_append_response (body, one));
  g_assert_cmpuint (body->len, ==, MMS_RESPONSE_LIMIT);
}

static void
test_attempt_claim (void)
{
  g_autofree char *directory = g_dir_make_tmp ("mms-policy-XXXXXX", NULL);
  g_autofree char *marker = g_build_filename (directory, "one.attempted", NULL);
  g_assert_true (mms_claim_attempt (marker));
  g_assert_false (mms_claim_attempt (marker));
  g_assert_cmpint (unlink (marker), ==, 0);
  g_assert_cmpint (rmdir (directory), ==, 0);
}

static void
test_notification_durability (void)
{
  g_autofree char *directory = g_dir_make_tmp ("mms-notify-XXXXXX", NULL);
  g_autofree char *path = g_build_filename (directory, "notification", NULL);
  g_autofree char *status = g_strconcat (path, ".status", NULL);
  g_autofree char *invalid = g_build_filename (directory, "absent", "notification", NULL);
  g_autofree char *data = NULL;
  g_assert_true (mms_save_received (path, (const guint8 *) "pdu", 3, "state", 5));
  g_assert_true (g_file_get_contents (path, &data, NULL, NULL));
  g_assert_cmpstr (data, ==, "pdu");
  g_assert_true (g_file_test (status, G_FILE_TEST_IS_REGULAR));
  g_assert_false (mms_save_received (invalid, (const guint8 *) "pdu", 3, "state", 5));
  unlink (path);
  unlink (status);
  rmdir (directory);
}

int
main (int argc, char **argv)
{
  g_test_init (&argc, &argv, NULL);
  g_test_add_func ("/mms/origin", test_origin);
  g_test_add_func ("/mms/response-limit", test_response_limit);
  g_test_add_func ("/mms/attempt-claim", test_attempt_claim);
  g_test_add_func ("/mms/notification-durability", test_notification_durability);
  return g_test_run ();
}
