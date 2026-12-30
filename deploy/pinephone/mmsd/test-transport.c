/* Run only in an isolated builder with a disposable HOME and private session bus.
 * Include the exact patched transport, linking its normal libmms dependencies. */
#include <gio/gio.h>

static gboolean fixture_status_write_failure;
static guint fixture_status_writes;
static guint fixture_status_successes;

static gboolean
fixture_set_contents_full (const gchar *filename, const gchar *contents, gssize length,
                           GFileSetContentsFlags flags, gint mode, GError **error)
{
  gboolean result;
  gboolean status = g_str_has_suffix (filename, ".status");
  if (status)
    fixture_status_writes++;
  if (fixture_status_write_failure && status)
    return FALSE;
  result = g_file_set_contents_full (filename, contents, length, flags, mode, error);
  if (status && result)
    fixture_status_successes++;
  return result;
}

#define g_file_set_contents_full fixture_set_contents_full
#include "service.c"
#undef g_file_set_contents_full

static GMainLoop *fixture_loop;
static guint fixture_hits;
static guint fixture_status;
static gboolean fixture_failed_result;
static char *fixture_path;
static SoupServerMessage *fixture_paused;

static void
fixture_handler (SoupServer *server, SoupServerMessage *message,
                 const char *path, GHashTable *query, gpointer user_data)
{
  fixture_hits++;
  if (g_str_equal (path, "/hold"))
    {
      fixture_paused = g_object_ref (message);
      soup_server_message_pause (message);
      return;
    }
  if (g_str_equal (path, "/lost"))
    {
      GIOStream *connection = soup_server_message_steal_connection (message);
      g_io_stream_close (connection, NULL, NULL);
      g_object_unref (connection);
      return;
    }
  if (g_str_equal (path, "/redirect"))
    {
      soup_server_message_set_redirect (message, 302, "/ok");
      return;
    }
  soup_server_message_set_status (message, 200, NULL);
  if (g_str_equal (path, "/large") || g_str_equal (path, "/chunked"))
    {
      char *body = g_malloc0 (MMS_RESPONSE_LIMIT + 1);
      soup_server_message_set_response (message, "application/octet-stream",
                                         SOUP_MEMORY_TAKE, body, MMS_RESPONSE_LIMIT + 1);
      if (g_str_equal (path, "/chunked"))
        soup_message_headers_set_encoding (soup_server_message_get_response_headers (message),
                                           SOUP_ENCODING_CHUNKED);
      return;
    }
  soup_server_message_set_response (message, "text/plain", SOUP_MEMORY_STATIC, "synthetic", 9);
}

static gboolean
fixture_result (struct mms_request *request)
{
  fixture_status = request->status;
  g_main_loop_quit (fixture_loop);
  return !fixture_failed_result;
}

static gboolean
fixture_backstop (gpointer user_data)
{
  g_error ("Synthetic MMS transport exceeded 10-second test backstop");
  return G_SOURCE_REMOVE;
}

static struct mms_service *
fixture_service (const char *url, const char *interface)
{
  struct mms_service *service = mms_service_create ();
  service->identity = g_strdup ("fixture");
  service->path = g_strdup ("/org/ofono/mms/fixture");
  service->mmsc = g_strdup (url);
  service->apn = g_strdup ("fixture");
  service->interface = g_strdup (interface);
  service->request_path = g_strdup_printf ("%s/", g_get_tmp_dir ());
  service->proxy_active = TRUE; /* Numeric loopback URL: avoid unrelated DNS. */
  service->web = soup_session_new ();
  return service;
}

static struct mms_request *
fixture_request (struct mms_service *service, gboolean post)
{
  struct mms_request *request = g_new0 (struct mms_request, 1);
  request->service = service;
  request->type = post ? MMS_REQUEST_TYPE_POST : MMS_REQUEST_TYPE_GET;
  request->location = g_strdup (service->mmsc);
  request->result_cb = fixture_result;
  if (post)
    {
      request->msg = g_new0 (struct mms_message, 1);
      request->msg->type = MMS_MESSAGE_TYPE_SEND_REQ;
      request->msg->uuid = g_strdup ("send-once");
      request->msg->path = g_strdup ("/org/ofono/mms/fixture/send_once");
      request->data_path = mms_store_get_path ("fixture", "send-once");
      request->fd = -1;
    }
  else
    {
      request->fd = g_file_open_tmp ("mms-response-XXXXXX", &request->data_path, NULL);
      g_assert_cmpint (request->fd, >=, 0);
    }
  return request;
}

static void
fixture_receive_failure (gboolean status_failure)
{
  const guint8 pdu[] = "\x8c\x84\x8d\x93\x85\x01\x01"
    "\x97" "+12025550100/TYPE=PLMN\0"
    "\x82" "+12025550102/TYPE=PLMN\0";
  struct mms_service *service = fixture_service ("http://127.0.0.1/unused", "lo");
  struct mms_request *request = fixture_request (service, FALSE);
  g_autofree char *original = mms_store_get_path ("fixture", "original-notification");
  g_autofree char *original_status = g_strconcat (original, ".status", NULL);
  request->status = 200;
  request->msg = g_new0 (struct mms_message, 1);
  request->msg->type = MMS_MESSAGE_TYPE_NOTIFICATION_IND;
  request->msg->uuid = g_strdup ("original-notification");
  request->msg->transaction_id = g_strdup ("synthetic");
  g_assert_true (g_file_set_contents (original, "original", 8, NULL));
  g_assert_true (g_file_set_contents (original_status, "original", 8, NULL));
  g_assert_cmpint (write (request->fd, pdu, sizeof pdu - 1), ==, sizeof pdu - 1);
  close (request->fd);
  request->fd = -1;
  fixture_status_writes = fixture_status_successes = 0;
  if (status_failure)
    fixture_status_write_failure = TRUE;
  else
    {
      g_free (service->request_path);
      service->request_path = g_strdup ("/no-such-mms-fixture-directory/");
    }
  g_assert_false (result_request_retrieve_conf (request));
  g_assert_cmpuint (fixture_status_writes, ==, 1);
  g_assert_cmpuint (fixture_status_successes, ==, status_failure ? 0 : 1);
  fixture_status_write_failure = FALSE;
  g_assert_true (g_file_test (original, G_FILE_TEST_IS_REGULAR));
  g_assert_true (g_file_test (original_status, G_FILE_TEST_IS_REGULAR));
  g_assert_nonnull (request->msg);
  g_assert_true (mms_requeue_request (request));
  g_assert_true (g_queue_pop_head (service->request_queue) == request);
  g_assert_cmpint (request->fd, >=, 0);
  close (request->fd);
  unlink (request->data_path);
  mms_message_free (request->msg);
  mms_request_destroy (request);
  unlink (original);
  unlink (original_status);
  mms_service_unref (service);
  g_print ("receive %s failure: original retained, GET retry recreated\n",
           status_failure ? "status-write" : "next-owner");
}

static void
fixture_run (const char *origin, const char *path, const char *interface,
             guint expected_status, guint expected_hits, gboolean post)
{
  g_autofree char *url = g_strconcat (origin, path, NULL);
  struct mms_service *service = fixture_service (url, interface);
  struct mms_request *request = fixture_request (service, post);
  struct mms_message *sent = request->msg;
  guint backstop;
  fixture_hits = 0;
  fixture_status = 0;
  fixture_failed_result = post;
  g_free (fixture_path);
  fixture_path = g_strdup (request->data_path);
  if (post)
    service->current_request_msg = process_request (request);
  else
    {
      create_new_web_message (request, "GET", url, &service->current_request_msg);
      g_assert_nonnull (service->current_request_msg);
      service->cancel_current_msg = g_cancellable_new ();
      start_response (request, service->current_request_msg);
    }
  if (g_str_equal (path, "/hold"))
    {
      g_source_remove (request->response_timeout);
      request->response_timeout = g_timeout_add (50, response_deadline, request);
    }
  backstop = g_timeout_add_seconds (10, fixture_backstop, NULL);
  g_main_loop_run (fixture_loop);
  g_source_remove (backstop);
  g_assert_cmpuint (fixture_status, ==, expected_status);
  g_assert_cmpuint (fixture_hits, ==, expected_hits);
  g_assert_null (service->current_request_msg);
  g_assert_cmpuint (g_queue_get_length (service->request_queue), ==, 0);
  if (post)
    {
      /* Reconstruct the same stored send as startup does. It must not send again. */
      struct mms_request *again;
      mms_service_unref (service);
      service = fixture_service (url, interface);
      again = fixture_request (service, TRUE);
      g_assert_null (process_request (again));
      g_assert_cmpuint (fixture_hits, ==, 1);
      mms_message_free (sent);
    }
  if (fixture_paused)
    {
      soup_server_message_unpause (fixture_paused);
      g_clear_object (&fixture_paused);
    }
  unlink (fixture_path);
  mms_service_unref (service);
  g_print ("transport %s: status=%u requests=%u\n", path, fixture_status, fixture_hits);
}

int
main (void)
{
  g_autoptr(GError) error = NULL;
  g_autoptr(GDBusConnection) bus = g_bus_get_sync (G_BUS_TYPE_SESSION, NULL, &error);
  SoupServer *server = soup_server_new (NULL, NULL);
  GSList *uris;
  g_autofree char *origin = NULL;
  g_autofree char *store = g_build_filename (g_get_home_dir (), ".mms", "fixture", NULL);
  g_autofree char *send_path = g_build_filename (store, "send-once", NULL);
  g_assert_no_error (error);
  __mms_dbus_set_connection (bus);
  g_log_set_default_handler (mms_private_log, NULL);
  {
    const guint8 short_push[] = {1, 6};
    const guint8 oversized_header[] = {1, 6, 127, 0xbe};
    guint offset;
    g_assert_false (mms_push_notify (short_push, 0, &offset));
    g_assert_false (mms_push_notify (short_push, 1, &offset));
    g_assert_false (mms_push_notify (short_push, 2, &offset));
    g_assert_false (mms_push_notify (oversized_header, sizeof oversized_header, &offset));
  }
  g_mkdir_with_parents (store, 0700);
  fixture_receive_failure (TRUE);
  fixture_receive_failure (FALSE);
  g_assert_true (g_file_set_contents (send_path, "synthetic", 9, NULL));
  fixture_loop = g_main_loop_new (NULL, FALSE);
  soup_server_add_handler (server, NULL, fixture_handler, NULL, NULL);
  g_assert_true (soup_server_listen_local (server, 0, SOUP_SERVER_LISTEN_IPV4_ONLY, &error));
  g_assert_no_error (error);
  uris = soup_server_get_uris (server);
  origin = g_uri_to_string (uris->data);
  origin[strlen (origin) - 1] = '\0';
  g_slist_free_full (uris, (GDestroyNotify) g_uri_unref);
  g_setenv ("MMS_CONTENT_ORIGIN", origin, TRUE);
  fixture_run (origin, "/ok", "lo", 200, 1, FALSE);
  fixture_run (origin, "/redirect", "lo", 302, 1, FALSE);
  fixture_run (origin, "/large", "lo", 007, 1, FALSE);
  fixture_run (origin, "/chunked", "lo", 007, 1, FALSE);
  fixture_run (origin, "/hold", "lo", 007, 1, FALSE);
  fixture_run (origin, "/ok", "no-such-mms0", 007, 0, FALSE);
  fixture_run (origin, "/lost", "lo", 007, 1, TRUE);
  soup_server_disconnect (server);
  g_object_unref (server);
  g_main_loop_unref (fixture_loop);
  g_free (fixture_path);
  return 0;
}
