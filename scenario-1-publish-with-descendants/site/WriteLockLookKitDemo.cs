// WriteLockLookKit, scenario 1: "Publish with descendants" holds the content lock for the whole branch.
// Compiled into a default Umbraco site. It only creates demo DATA at start-up. It adds no runtime behaviour: nothing
// here runs while the demonstration publishes and saves, so the failure comes from stock Umbraco code.
//
//   WriteLockLookKit__DemoSeedPages=N   At start-up, if the site has no demo content yet, create "WriteLockLookKit Demo
//                                       Site" with N published pages (deterministic Bogus text), plus a small
//                                       "WriteLockLookKit Other Site". Default 0.
//   WriteLockLookKit__DemoDrafts=on     With seeding, after the initial publish, save one draft edit on every page, as a
//                                       site with a batch of pending changes would have, so that "publish with
//                                       descendants" has real work to do.
//   WriteLockLookKit__DemoOtherPages=M  With seeding, M further published pages in "WriteLockLookKit Other Site", so that
//                                       readers have pages outside the published branch. Default 200.
//   WriteLockLookKit__EditorBEmail / __EditorBPassword, WriteLockLookKit__ReaderCEmail / __ReaderCPassword
//                                       With seeding, also create back-office users (Editors group) for editor B and reader C.
//                                       Each session needs its own user: a second sign-in by the same user ends the first.
using Bogus;
using Umbraco.Cms.Core;
using Umbraco.Cms.Core.Composing;
using Umbraco.Cms.Core.DependencyInjection;
using Umbraco.Cms.Core.Events;
using Umbraco.Cms.Core.Models;
using Umbraco.Cms.Core.Models.Membership;
using Umbraco.Cms.Core.Notifications;
using Umbraco.Cms.Core.Scoping;
using Umbraco.Cms.Core.Services;
using Umbraco.Cms.Core.Strings;

namespace Demo;

public sealed class WriteLockLookKitDemoComposer : IComposer
{
    public void Compose(IUmbracoBuilder builder)
    {
        if (int.TryParse(builder.Config["WriteLockLookKit:DemoSeedPages"], out var pages) && pages > 0)
        {
            builder.AddNotificationAsyncHandler<UmbracoApplicationStartedNotification, WriteLockLookKitDemoSeeder>();
        }
    }
}

/// <summary>Creates the demo content once, deterministically.</summary>
public sealed class WriteLockLookKitDemoSeeder : INotificationAsyncHandler<UmbracoApplicationStartedNotification>
{
    private readonly IContentTypeService _contentTypeService;
    private readonly IContentService _contentService;
    private readonly ICoreScopeProvider _scopeProvider;
    private readonly IShortStringHelper _shortStringHelper;
    private readonly IUserService _userService;
    private readonly IConfiguration _config;
    private readonly ILogger<WriteLockLookKitDemoSeeder> _logger;

    public WriteLockLookKitDemoSeeder(IContentTypeService contentTypeService, IContentService contentService, ICoreScopeProvider scopeProvider,
        IShortStringHelper shortStringHelper, IUserService userService, IConfiguration config, ILogger<WriteLockLookKitDemoSeeder> logger)
    {
        _contentTypeService = contentTypeService;
        _contentService = contentService;
        _scopeProvider = scopeProvider;
        _shortStringHelper = shortStringHelper;
        _userService = userService;
        _config = config;
        _logger = logger;
    }

    public async Task HandleAsync(UmbracoApplicationStartedNotification notification, CancellationToken cancellationToken)
    {
        if (_contentTypeService.Get("wllkPage") is not null)
        {
            return;
        }

        var pages = int.Parse(_config["WriteLockLookKit:DemoSeedPages"]!);
        var started = DateTime.UtcNow;
        Seed(pages);

        await CreateUserAsync("EditorB", "Editor B");
        await CreateUserAsync("ReaderC", "Reader C");
        _logger.LogWarning("WriteLockLookKit: seeded {Pages} pages in {Seconds:F0} s", pages, (DateTime.UtcNow - started).TotalSeconds);
    }

    private async Task CreateUserAsync(string key, string name)
    {
        var email = _config[$"WriteLockLookKit:{key}Email"];
        var password = _config[$"WriteLockLookKit:{key}Password"];
        if (string.IsNullOrEmpty(email) || string.IsNullOrEmpty(password))
        {
            return;
        }

        var created = await _userService.CreateAsync(
            Constants.Security.SuperUserKey,
            new UserCreateModel { Email = email, UserName = email, Name = name, UserGroupKeys = new HashSet<Guid> { Constants.Security.EditorGroupKey } },
            approveUser: true);
        if (!created.Success || created.Result.CreatedUser is null)
        {
            _logger.LogError("WriteLockLookKit: could not create {Name} ({Status})", name, created.Status);
            return;
        }

        var changed = await _userService.ChangePasswordAsync(Constants.Security.SuperUserKey, new ChangeUserPasswordModel { UserKey = created.Result.CreatedUser.Key, NewPassword = password });
        _logger.LogWarning("WriteLockLookKit: {Name} created (password set: {Success})", name, changed.Success);
    }

    private void Seed(int pages)
    {
        ContentType folder = NewType("wllkFolder", "WriteLockLookKit Folder");
        ContentType page = NewType("wllkPage", "WriteLockLookKit Page");
        AddText(page, "summary", "Summary", Constants.DataTypes.Textarea, Constants.PropertyEditors.Aliases.TextArea, ValueStorageType.Ntext);
        AddText(page, "body", "Body", Constants.DataTypes.RichtextEditor, Constants.PropertyEditors.Aliases.RichText, ValueStorageType.Ntext);
        _contentTypeService.Save(page);
        folder.AllowedAsRoot = true;
        folder.AllowedContentTypes = new[] { new ContentTypeSort(folder.Key, 0, folder.Alias), new ContentTypeSort(page.Key, 1, page.Alias) };
        _contentTypeService.Save(folder);
        page.AllowedContentTypes = new[] { new ContentTypeSort(page.Key, 0, page.Alias) };
        _contentTypeService.Save(page);

        // A second, small site for "another editor's" page, outside the demo site.
        IContent other = new Content("WriteLockLookKit Other Site", Constants.System.Root, folder);
        IContent otherPage = new Content("Another editor's page", -1, page);
        IContent site = new Content("WriteLockLookKit Demo Site", Constants.System.Root, folder);
        using (ICoreScope scope = _scopeProvider.CreateCoreScope())
        {
            using (scope.Notifications.Suppress())
            {
                _contentService.Save(other);
                otherPage.ParentId = other.Id;
                _contentService.Save(otherPage);
                _contentService.Save(site);
            }

            scope.Complete();
        }

        // Pages in the other site, outside the published branch (the readers' "outside the branch" pages).
        var otherPages = int.TryParse(_config["WriteLockLookKit:DemoOtherPages"], out var op) ? op : 200;
        using (ICoreScope scope = _scopeProvider.CreateCoreScope())
        {
            using (scope.Notifications.Suppress())
            {
                var list = new List<IContent>();
                for (var i = 0; i < otherPages; i++)
                {
                    var faker = new Faker { Random = new Randomizer(14195 * 100_003 + 9_000_000 + i) };
                    var c = new Content($"{faker.Lorem.Sentence(3).TrimEnd('.')} other {i:D5}", other.Id, page);
                    c.SetValue("summary", faker.Lorem.Paragraph(3));
                    c.SetValue("body", $"<p>{string.Join("</p><p>", faker.Lorem.Paragraphs(faker.Random.Int(3, 8), "|").Split('|'))}</p>");
                    list.Add(c);
                }

                _contentService.Save(list);
            }

            scope.Complete();
        }

        var sections = Math.Max(1, pages / 100);
        var index = 0;
        for (var s = 0; s < sections && index < pages; s++)
        {
            IContent section = new Content($"Section {s + 1}", site.Id, folder);
            var batch = new List<IContent>();
            using ICoreScope scope = _scopeProvider.CreateCoreScope();
            using (scope.Notifications.Suppress())
            {
                _contentService.Save(section);
                for (var p = 0; p < 100 && index < pages; p++, index++)
                {
                    var faker = new Faker { Random = new Randomizer(14195 * 100_003 + index) };
                    var c = new Content($"{faker.Lorem.Sentence(3).TrimEnd('.')} {index:D5}", section.Id, page);
                    c.SetValue("summary", faker.Lorem.Paragraph(3));
                    c.SetValue("body", $"<p>{string.Join("</p><p>", faker.Lorem.Paragraphs(faker.Random.Int(3, 8), "|").Split('|'))}</p>");
                    batch.Add(c);
                }

                _contentService.Save(batch);
            }

            scope.Complete();
        }

        foreach (IContent root in new[] { site, other })
        {
            _contentService.PublishBranch(_contentService.GetById(root.Id)!, PublishBranchFilter.IncludeUnpublished, new[] { "*" });
        }

        if (string.Equals(_config["WriteLockLookKit:DemoDrafts"], "on", StringComparison.OrdinalIgnoreCase))
        {
            var drafts = 0;
            foreach (IContent sectionNode in _contentService.GetPagedChildren(site.Id, 0, 1000, out _))
            {
                List<IContent> children = _contentService.GetPagedChildren(sectionNode.Id, 0, 1000, out _).ToList();
                using ICoreScope scope = _scopeProvider.CreateCoreScope();
                using (scope.Notifications.Suppress())
                {
                    foreach (IContent child in children)
                    {
                        var faker = new Faker { Random = new Randomizer(14195 * 100_003 + 7_000_000 + child.Id) };
                        child.SetValue("summary", faker.Lorem.Paragraph(4));
                    }

                    _contentService.Save(children);
                    drafts += children.Count;
                }

                scope.Complete();
            }

            _logger.LogWarning("WriteLockLookKit: saved {Drafts} draft edits (unpublished changes)", drafts);
        }
    }

    private ContentType NewType(string alias, string name)
    {
        var type = new ContentType(_shortStringHelper, -1) { Alias = alias, Name = name, Icon = "icon-document" };
        type.AddPropertyGroup("content", "Content");
        AddText(type, "title", "Title", Constants.DataTypes.Textbox, Constants.PropertyEditors.Aliases.TextBox, ValueStorageType.Nvarchar);
        _contentTypeService.Save(type);
        return type;
    }

    private void AddText(ContentType type, string alias, string name, int dataTypeId, string editorAlias, ValueStorageType storage) =>
        type.AddPropertyType(new PropertyType(_shortStringHelper, editorAlias, storage, alias) { Name = name, DataTypeId = dataTypeId }, "content");
}
