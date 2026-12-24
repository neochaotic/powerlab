package v2_test

import (
	"testing"

	"gotest.tools/v3/assert"

	"github.com/compose-spec/compose-go/v2/types"
	"github.com/neochaotic/powerlab/backend/app-management/codegen"
	"github.com/neochaotic/powerlab/backend/app-management/common"
	v2 "github.com/neochaotic/powerlab/backend/app-management/route/v2"
	"github.com/neochaotic/powerlab/backend/app-management/service"
	"github.com/neochaotic/powerlab/backend/common/utils/logger"
)

func TestFilterCatalogByCategory(t *testing.T) {
	logger.LogInitConsoleOnly()

	catalog := map[string]*service.ComposeApp{}

	filteredCatalog := v2.FilterCatalogByCategory(catalog, "test")
	assert.Equal(t, len(filteredCatalog), 0)

	catalog["test"] = &service.ComposeApp{
		Extensions: map[string]interface{}{
			common.ComposeExtensionNameXCasaOS: map[string]interface{}{
				"category": "test",
			},
		},
	}

	filteredCatalog = v2.FilterCatalogByCategory(catalog, "test")
	assert.Equal(t, len(filteredCatalog), 1)

	catalog["test2"] = &service.ComposeApp{
		Extensions: map[string]interface{}{
			common.ComposeExtensionNameXCasaOS: map[string]interface{}{
				"category": "test2",
			},
		},
	}

	filteredCatalog = v2.FilterCatalogByCategory(catalog, "test")
	assert.Equal(t, len(filteredCatalog), 1)
}

func TestFilterCatalogByAuthorType(t *testing.T) {
	logger.LogInitConsoleOnly()

	catalog := map[string]*service.ComposeApp{}

	filteredCatalog := v2.FilterCatalogByAuthorType(catalog, "test")
	assert.Equal(t, len(filteredCatalog), 0)

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, codegen.AuthorTypeByCasaOS)
	assert.Equal(t, len(filteredCatalog), 0)

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, codegen.AuthorTypeOfficial)
	assert.Equal(t, len(filteredCatalog), 0)

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, codegen.AuthorTypeCommunity)
	assert.Equal(t, len(filteredCatalog), 0)

	catalog["test"] = &service.ComposeApp{
		Extensions: map[string]interface{}{
			common.ComposeExtensionNameXCasaOS: map[string]interface{}{
				"author": common.ComposeAppAuthorCasaOSTeam,
			},
		},
	}

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, "test")
	assert.Equal(t, len(filteredCatalog), 0)

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, codegen.AuthorTypeByCasaOS)
	assert.Equal(t, len(filteredCatalog), 1)

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, codegen.AuthorTypeOfficial)
	assert.Equal(t, len(filteredCatalog), 0)

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, codegen.AuthorTypeCommunity)
	assert.Equal(t, len(filteredCatalog), 0)

	catalog["test2"] = &service.ComposeApp{
		Extensions: map[string]interface{}{
			common.ComposeExtensionNameXCasaOS: map[string]interface{}{
				"author":    "test2",
				"developer": "test2",
			},
		},
	}

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, "test")
	assert.Equal(t, len(filteredCatalog), 0)

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, codegen.AuthorTypeByCasaOS)
	assert.Equal(t, len(filteredCatalog), 1)

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, codegen.AuthorTypeOfficial)
	assert.Equal(t, len(filteredCatalog), 1)

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, codegen.AuthorTypeCommunity)
	assert.Equal(t, len(filteredCatalog), 0)

	catalog["test3"] = &service.ComposeApp{
		Extensions: map[string]interface{}{
			common.ComposeExtensionNameXCasaOS: map[string]interface{}{
				"author":    "test3",
				"developer": "syncthing",
			},
		},
	}

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, "test")
	assert.Equal(t, len(filteredCatalog), 0)

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, codegen.AuthorTypeByCasaOS)
	assert.Equal(t, len(filteredCatalog), 1)

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, codegen.AuthorTypeOfficial)
	assert.Equal(t, len(filteredCatalog), 1)

	filteredCatalog = v2.FilterCatalogByAuthorType(catalog, codegen.AuthorTypeCommunity)
	assert.Equal(t, len(filteredCatalog), 1)
}

func TestFilterCatalogByAppStoreID(t *testing.T) {
	logger.LogInitConsoleOnly()

	catalog := map[string]*service.ComposeApp{}

	filteredCatalog := v2.FilterCatalogByAppStoreID(catalog, []string{"test"})
	assert.Equal(t, len(filteredCatalog), 0)

	catalog["test"] = &service.ComposeApp{
		Extensions: map[string]interface{}{
			common.ComposeExtensionNameXCasaOS: map[string]interface{}{
				"main": "test",
			},
		},
		Services: types.Services{
			"test": {
				Name: "test",
				Extensions: map[string]interface{}{
					common.ComposeExtensionNameXCasaOS: map[string]interface{}{
						"app_store_id": "test",
					},
				},
			},
		},
	}

	filteredCatalog = v2.FilterCatalogByAppStoreID(catalog, []string{"test"})
	assert.Equal(t, len(filteredCatalog), 1)

	catalog["test2"] = &service.ComposeApp{
		Extensions: map[string]interface{}{
			common.ComposeExtensionNameXCasaOS: map[string]interface{}{
				"main": "test2",
			},
		},
		Services: types.Services{
			"test2": {
				Name: "test2",
				Extensions: map[string]interface{}{
					common.ComposeExtensionNameXCasaOS: map[string]interface{}{
						"app_store_id": "test2",
					},
				},
			},
		},
	}

	filteredCatalog = v2.FilterCatalogByAppStoreID(catalog, []string{"test"})
	assert.Equal(t, len(filteredCatalog), 1)

	filteredCatalog = v2.FilterCatalogByAppStoreID(catalog, []string{"test", "test2"})
	assert.Equal(t, len(filteredCatalog), 2)

	filteredCatalog = v2.FilterCatalogByAppStoreID(catalog, []string{"test", "test2", "test3"})
	assert.Equal(t, len(filteredCatalog), 2)

	filteredCatalog = v2.FilterCatalogByAppStoreID(catalog, []string{"test1", "test2", "test3"})
	assert.Equal(t, len(filteredCatalog), 1)
}
