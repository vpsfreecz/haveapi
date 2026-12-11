# Exercise generated response decoding without starting a live API server.
require 'tmpdir'
require 'open3'
require 'haveapi/go_client'

RSpec.describe HaveAPI::GoClient::Generator do
  it 'decodes described global metadata independently of blocking and output layout' do
    Dir.mktmpdir('haveapi-go-metadata-') do |dir|
      generator = described_class.from_description(
        metadata_description, dir, module: 'example.test/metadata-client', package: 'client'
      )
      generator.generate
      File.write(File.join(dir, 'client', 'metadata_test.go'), metadata_runtime_spec)
      generator.go_fmt
      stdout, stderr, status = Open3.capture3({ 'CGO_ENABLED' => '0' }, 'go', 'test', './...', chdir: dir)
      expect(status).to be_success, "generated metadata fixture failed: #{stdout}\n#{stderr}"
    end
  end

  def metadata_description
    fields = { manifest_digest: { type: 'String' }, plans_to_disable: { type: 'Integer' } }
    meta = { global: { output: { parameters: fields } } }
    actions = %w[hash object hash_list object_list].to_h do |layout|
      [layout.to_sym, metadata_action("/#{layout}", output: { layout:, namespace: 'snapshots', parameters: { id: { type: 'Integer' } } }, meta:)]
    end
    actions[:preview] = metadata_action('/preview', output: {
      layout: 'hash_list', namespace: 'snapshots', parameters: {
        id: { type: 'Integer' }, dataset_id: { type: 'Integer' }, dataset_name: { type: 'String' },
        created_at: { type: 'Datetime', nullable: true }, label: { type: 'String', nullable: true }
      }
    }, meta:)
    actions[:metadata_only] = metadata_action('/metadata_only', method: 'GET', meta:)
    actions[:plain] = metadata_action('/plain')
    actions[:remove] = metadata_action('/remove', meta: {
      global: { output: { parameters: fields.merge(action_state_id: { type: 'Integer' }) } }
    }, blocking: true)
    poll_fields = { status: { type: 'String' }, current: { type: 'Integer' }, total: { type: 'Integer' } }
    {
      authentication: {}, meta: { namespace: '_meta' }, resources: {
        widget: { resources: {}, actions: },
        action_state: { resources: {}, actions: {
          show: metadata_action('/states/{action_state_id}', output: {
            layout: 'object', namespace: 'action_state', parameters: { id: { type: 'Integer' } }
          }),
          poll: metadata_action('/states/{action_state_id}/poll', input: {
            layout: 'object', namespace: 'action_state',
            parameters: poll_fields.merge(timeout: { type: 'Float' }, update_in: { type: 'Float' })
          }, output: {
            layout: 'object', namespace: 'action_state', parameters: poll_fields.merge(finished: { type: 'Boolean' })
          }),
          cancel: metadata_action('/states/{action_state_id}/cancel')
        } }
      }
    }
  end

  def metadata_action(path, method: 'POST', input: nil, output: nil, meta: {}, blocking: false)
    { path:, method:, aliases: [], input:, output:, meta:, blocking: }
  end

  def metadata_runtime_spec
    <<~GO
      package client

      import (
        "io"
        "net/http"
        "reflect"
        "strings"
        "testing"
      )

      type metadataTransport struct {
        t *testing.T
        body string
        method string
        path string
        calls int
      }

      func (transport *metadataTransport) RoundTrip(req *http.Request) (*http.Response, error) {
        transport.calls++
        if req.Method != transport.method || req.URL.Path != transport.path {
          transport.t.Fatalf("unexpected request: %s %s", req.Method, req.URL.Path)
        }
        return &http.Response{StatusCode: 200, Header: make(http.Header), Body: io.NopCloser(strings.NewReader(transport.body)), Request: req}, nil
      }

      func metadataClient(t *testing.T, path, method, body string) *Client {
        t.Helper()
        transport := &metadataTransport{t: t, path: path, method: method, body: body}
        t.Cleanup(func() {
          if transport.calls != 1 { t.Errorf("expected one request, got %d", transport.calls) }
        })
        client := New("https://example.test")
        client.SetHTTPClient(&http.Client{Transport: transport})
        return client
      }

      func TestNonblockingPreviewMetadata(t *testing.T) {
        for _, rows := range []string{
          `[{"id":12,"dataset_id":4,"dataset_name":"root/child","created_at":null,"label":null}]`,
          `[]`,
        } {
          t.Run(rows, func(t *testing.T) {
            client := metadataClient(t, "/preview", "POST", `{"status":true,"response":{"snapshots":`+rows+`,"_meta":{"manifest_digest":"v3:fixture","plans_to_disable":2}}}`)
            resp, err := client.Widget.Preview.Call()
            if err != nil || !resp.Status { t.Fatalf("preview failed: %v, %#v", err, resp) }
            if resp.Response.Meta == nil { t.Fatal("global metadata missing") }
            var digest string = resp.Response.Meta.ManifestDigest
            var plans int64 = resp.Response.Meta.PlansToDisable
            if digest != "v3:fixture" || plans != 2 { t.Fatalf("wrong metadata: %#v", resp.Response.Meta) }
            if rows == "[]" {
              if resp.Output == nil || len(resp.Output) != 0 { t.Fatalf("wrong empty list: %#v", resp.Output) }
            } else {
              if len(resp.Output) != 1 { t.Fatalf("wrong list: %#v", resp.Output) }
              row := resp.Output[0]
              if row.Id != 12 || row.DatasetId != 4 || row.DatasetName != "root/child" || row.CreatedAt != "" || row.Label != "" {
                t.Fatalf("wrong typed row: %#v", row)
              }
              if row != resp.Response.Snapshots[0] { t.Fatal("convenience output lost response rows") }
            }
            if _, ok := interface{}(resp).(interface{ IsBlocking() bool }); ok { t.Fatal("nonblocking preview has blocking helpers") }
          })
        }
      }

      func TestMetadataResponseLayouts(t *testing.T) {
        for _, layout := range []string{"hash", "object", "hash_list", "object_list", "metadata_only"} {
          t.Run(layout, func(t *testing.T) {
            rows := `"snapshots":{"id":12},`
            if strings.HasSuffix(layout, "_list") { rows = `"snapshots":[{"id":12}],` }
            method := "POST"
            if layout == "metadata_only" { rows = ""; method = "GET" }
            client := metadataClient(t, "/"+layout, method, `{"status":true,"response":{`+rows+`"_meta":{"manifest_digest":"v3:layout","plans_to_disable":3}}}`)
            var response interface{}
            var err error
            switch layout {
            case "hash": response, err = client.Widget.Hash.Call()
            case "object": response, err = client.Widget.Object.Call()
            case "hash_list": response, err = client.Widget.HashList.Call()
            case "object_list": response, err = client.Widget.ObjectList.Call()
            case "metadata_only": response, err = client.Widget.MetadataOnly.Call()
            }
            if err != nil { t.Fatal(err) }
            value := reflect.ValueOf(response).Elem()
            if !value.FieldByName("Envelope").Elem().FieldByName("Status").Bool() { t.Fatal("unsuccessful envelope") }
            meta := value.FieldByName("Response").Elem().FieldByName("Meta").Elem()
            if meta.FieldByName("ManifestDigest").String() != "v3:layout" || meta.FieldByName("PlansToDisable").Int() != 3 { t.Fatal("metadata not decoded") }
            if layout != "metadata_only" {
              output := value.FieldByName("Output")
              if strings.HasSuffix(layout, "_list") { output = output.Index(0) }
              if output.Elem().FieldByName("Id").Int() != 12 { t.Fatal("output not decoded") }
            }
          })
        }
      }

      func TestBlockingMetadataPreserved(t *testing.T) {
        client := metadataClient(t, "/remove", "POST", `{"status":true,"response":{"_meta":{"action_state_id":17,"manifest_digest":"v3:blocking","plans_to_disable":4}}}`)
        resp, err := client.Widget.Remove.Call()
        if err != nil || !resp.Status { t.Fatalf("remove failed: %v, %#v", err, resp) }
        var blocking BlockingOperationWatcher = resp
        if !blocking.IsBlocking() || resp.Response.Meta.ActionStateId != 17 || resp.Response.Meta.ManifestDigest != "v3:blocking" || resp.Response.Meta.PlansToDisable != 4 {
          t.Fatalf("blocking metadata changed: %#v", resp.Response.Meta)
        }
      }

      func TestUndescribedMetadataDoesNotAddResponse(t *testing.T) {
        client := metadataClient(t, "/plain", "POST", `{"status":true,"response":null}`)
        resp, err := client.Widget.Plain.Call()
        if err != nil || !resp.Status { t.Fatalf("plain action failed: %v, %#v", err, resp) }
        if _, exists := reflect.TypeOf(*resp).FieldByName("Response"); exists { t.Fatal("plain action gained described output") }
      }
    GO
  end
end
