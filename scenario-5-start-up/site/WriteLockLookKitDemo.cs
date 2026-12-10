// WriteLockLookKit, scenario 5: start-up and catch-up work holds the content read lock while other editors save.
// Compiled into a default Umbraco site. It creates demo DATA at start-up and, only when switched on, registers one
// inert URL segment provider (see below). Nothing here runs while the demonstration saves.
//
//   WriteLockLookKit__DemoSeedPages=N   At start-up, if the site has no demo content yet, create "WriteLockLookKit Demo
//                                       Site" with N published pages of one document type, "WriteLockLookKit Page"
//                                       (deterministic Bogus text), in sections of 100. Default 0.
//   WriteLockLookKit__DemoProperties=P  Properties per page, at least 3 (title, summary, body), plus P - 3 further text
//                                       fields. Default 8.
//   WriteLockLookKit__DemoOtherPages=M  With seeding, a small "WriteLockLookKit Other Site" with M published pages of a
//                                       DIFFERENT document type, "WriteLockLookKit Other Page". Default 200.
//   WriteLockLookKit__DemoUrlSegmentProvider=on
//                                       Register one extra URL segment provider, appended after Umbraco's default one,
//                                       so it never supplies a segment. This is what a deployment that adds a package
//                                       with a URL segment provider does: Umbraco notices that the list of providers
//                                       has changed, and rebuilds every document's URL segments at start-up.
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
        if (string.Equals(builder.Config["WriteLockLookKit:DemoUrlSegmentProvider"], "on", StringComparison.OrdinalIgnoreCase))
        {
            builder.UrlSegmentProviders().Append<WriteLockLookKitInertUrlSegmentProvider>();
        }

        if (int.TryParse(builder.Config["WriteLockLookKit:DemoSeedPages"], out var pages) && pages > 0)
        {
            builder.AddNotificationAsyncHandler<UmbracoApplicationStartedNotification, WriteLockLookKitDemoSeeder>();
        }
    }
}

/// <summary>
/// Never supplies a segment (Umbraco's default provider, registered before it, always does), and never reports a change.
/// Only its type name matters: it changes the list of providers that Umbraco compares at start-up.
/// </summary>
public sealed class WriteLockLookKitInertUrlSegmentProvider : IUrlSegmentProvider
{
    public string? GetUrlSegment(IContentBase content, string? culture = null) => null;

    public bool HasUrlSegmentChanged(IContentBase content, string? currentPublishedSegment, string? culture) => false;
}

/// <summary>Creates the demo content once, deterministically.</summary>
public sealed class WriteLockLookKitDemoSeeder : INotificationAsyncHandler<UmbracoApplicationStartedNotification>
{
    private const int SeedBase = 14195 * 100_003 + 5_000_000;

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
        var properties = Math.Max(3, int.TryParse(_config["WriteLockLookKit:DemoProperties"], out var p) ? p : 8);
        var otherPages = int.TryParse(_config["WriteLockLookKit:DemoOtherPages"], out var o) ? o : 200;
        var started = DateTime.UtcNow;
        Seed(pages, properties, otherPages);

        await CreateUserAsync("EditorB", "Editor B");
        await CreateUserAsync("ReaderC", "Reader C");
        _logger.LogWarning("WriteLockLookKit: seeded {Pages} pages with {Properties} properties in {Seconds:F0} s", pages, properties, (DateTime.UtcNow - started).TotalSeconds);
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

    private void Seed(int pages, int properties, int otherPages)
    {
        ContentType folder = NewType("wllkFolder", "WriteLockLookKit Folder");
        ContentType page = NewType("wllkPage", "WriteLockLookKit Page");
        ContentType otherType = NewType("wllkOtherPage", "WriteLockLookKit Other Page");
        foreach (ContentType t in new[] { page, otherType })
        {
            AddProperty(t, "summary", "Summary", Constants.DataTypes.Textarea, Constants.PropertyEditors.Aliases.TextArea, ValueStorageType.Ntext);
            AddProperty(t, "body", "Body", Constants.DataTypes.RichtextEditor, Constants.PropertyEditors.Aliases.RichText, ValueStorageType.Ntext);
        }

        var extra = properties - 3;
        for (var i = 1; i <= extra; i++)
        {
            if (i % 2 == 1)
            {
                AddProperty(page, $"field{i:D2}", $"Field {i:D2}", Constants.DataTypes.Textbox, Constants.PropertyEditors.Aliases.TextBox, ValueStorageType.Nvarchar);
            }
            else
            {
                AddProperty(page, $"field{i:D2}", $"Field {i:D2}", Constants.DataTypes.Textarea, Constants.PropertyEditors.Aliases.TextArea, ValueStorageType.Ntext);
            }
        }

        _contentTypeService.Save(page);
        _contentTypeService.Save(otherType);
        folder.AllowedAsRoot = true;
        folder.AllowedContentTypes = new[]
        {
            new ContentTypeSort(folder.Key, 0, folder.Alias), new ContentTypeSort(page.Key, 1, page.Alias), new ContentTypeSort(otherType.Key, 2, otherType.Alias),
        };
        _contentTypeService.Save(folder);

        // A second, small site of a different document type, for "another editor's" page and the readers' outside pages.
        IContent other = new Content("WriteLockLookKit Other Site", Constants.System.Root, folder);
        IContent site = new Content("WriteLockLookKit Demo Site", Constants.System.Root, folder);
        using (ICoreScope scope = _scopeProvider.CreateCoreScope())
        {
            using (scope.Notifications.Suppress())
            {
                _contentService.Save(other);
                _contentService.Save(new Content("Another editor's page", other.Id, otherType));
                _contentService.Save(Enumerable.Range(0, otherPages).Select(i => NewPage($"other {i:D5}", other.Id, otherType, 900_000 + i, 0)).ToList());
                _contentService.Save(site);
            }

            scope.Complete();
        }

        _contentService.PublishBranch(_contentService.GetById(other.Id)!, PublishBranchFilter.IncludeUnpublished, new[] { "*" });
        _contentService.Publish(_contentService.GetById(site.Id)!, new[] { "*" });

        // Sections of 100 pages, each saved and published in its own transactions.
        var sections = (pages + 99) / 100;
        for (int s = 0, index = 0; s < sections; s++)
        {
            IContent section = new Content($"Section {s + 1}", site.Id, folder);
            using (ICoreScope scope = _scopeProvider.CreateCoreScope())
            {
                using (scope.Notifications.Suppress())
                {
                    _contentService.Save(section);
                    var batch = new List<IContent>();
                    for (var b = 0; b < 100 && index < pages; b++, index++)
                    {
                        batch.Add(NewPage($"{index:D5}", section.Id, page, index, extra));
                    }

                    _contentService.Save(batch);
                }

                scope.Complete();
            }

            _contentService.PublishBranch(_contentService.GetById(section.Id)!, PublishBranchFilter.IncludeUnpublished, new[] { "*" });
        }
    }

    private static IContent NewPage(string suffix, int parentId, IContentType type, int index, int extra)
    {
        var faker = new Faker { Random = new Randomizer(SeedBase + index) };
        var c = new Content($"{faker.Lorem.Sentence(3).TrimEnd('.')} {suffix}", parentId, type);
        c.SetValue("title", faker.Lorem.Sentence(faker.Random.Int(4, 8)));
        c.SetValue("summary", faker.Lorem.Paragraph(3));
        c.SetValue("body", $"<p>{string.Join("</p><p>", faker.Lorem.Paragraphs(faker.Random.Int(3, 8), "|").Split('|'))}</p>");
        for (var i = 1; i <= extra; i++)
        {
            c.SetValue($"field{i:D2}", i % 2 == 1 ? faker.Lorem.Sentence(faker.Random.Int(4, 10)) : faker.Lorem.Paragraph(2));
        }

        return c;
    }

    private ContentType NewType(string alias, string name)
    {
        var type = new ContentType(_shortStringHelper, -1) { Alias = alias, Name = name, Icon = "icon-document" };
        type.AddPropertyGroup("content", "Content");
        AddProperty(type, "title", "Title", Constants.DataTypes.Textbox, Constants.PropertyEditors.Aliases.TextBox, ValueStorageType.Nvarchar);
        _contentTypeService.Save(type);
        return type;
    }

    private void AddProperty(ContentType type, string alias, string name, int dataTypeId, string editorAlias, ValueStorageType storage) =>
        type.AddPropertyType(new PropertyType(_shortStringHelper, editorAlias, storage, alias) { Name = name, DataTypeId = dataTypeId }, "content");
}
